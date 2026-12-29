-- The restart: the game's abandon with its jump to the village blocked, then a reload of the quest.
-- Phases: idle -> [pausing -> asking ->] ending_quest -> waiting_for_black -> loading_quest -> idle
-- pausing, asking ("Hold before restart"): the question over the paused quest. No -> idle: the quest, or the ending
-- of a failed one, continues where it was.
-- The "Restart flow" section has the phases in this order; two of its steps run from the game's own calls (Hooks).
local util = require("QuickQuestRestart.util")
local question_box = require("QuickQuestRestart.question_box")
local try, try_call, singleton, type_def, enum = util.try, util.try_call, util.singleton, util.type_def, util.enum
local arg_u32, skip_while, log_info, set_status = util.arg_u32, util.skip_while, util.log_info, util.set_status

local QUEST_STATUS = enum("snow.QuestManager.Status", { "Ready", "Play", "Failed", "Reset" })
local GAME_STATUS  = enum("snow.SnowGameManager.StatusType", { "Village", "Quest" })
-- 1 WaitEndTimer, 2-8 camera (3 waits for the fade-out), 9 Stamp, 10 WaitFadeOut, 15 End
local END_FLOW     = enum("snow.QuestManager.EndFlow", { "WaitFadeCameraDemo", "LoadCameraDemo", "WaitFadeOut" })
local DIALOG_STATE = enum("snow.gui.GuiCommonDialogWindow.DialogAnimState", { "FADE_IN", "DISPLAY" })

---- State ---------------------------------------------------------------------
local phase, phase_seconds = "idle", 0
local restart_requested = false   -- by the hotkeys or menus; also answers Yes while asking
local fade_shortened = false      -- this restart has replaced the ending's fade-out with a short one

local function set_phase(new_phase) phase, phase_seconds = new_phase, 0 end

local function is_asking() return phase == "pausing" or phase == "asking" end   -- the quest is untouched
local function is_restarting() return phase ~= "idle" and not is_asking() end
local function is_blocking_quest_exit() return phase == "ending_quest" or phase == "waiting_for_black" end

---- Reload and cleanup --------------------------------------------------------
-- Arena counter quests: departing from the counter puts on the picked arena set and its item kit
-- (setupArenaEquip), and the quest's end gives the hunter's own gear and pouch back (restorationArenaEquip).
-- The abandon would do that too, so a restart skips it: the arena set stays on and the reload refills the kit.
-- Calling setupArenaEquip again instead crashed: it needs the counter screen's loaded equipment.
local function is_arena_counter_quest(quest_manager)
    return quest_manager:call("isArenaCounterQuest")
        and quest_manager:get_field("_ArenaEquipKeep") ~= nil   -- the arena set is on (own gear kept aside)
end

-- Restarting right after a faint leaves this on, and the next quest's followers warp non-stop.
local function clear_cart_flag()
    singleton("snow.CameraManager"):set_field("_IsTransportNekotaku", false)
end

local function clear_leftover_ui()
    local gui_manager = singleton("snow.gui.GuiManager")
    -- Close the popup (also while fading in) and drop queued ones.
    local dialog = gui_manager:call("get_refGuiCommonDialogWindow")
    local queue, state = dialog:get_field("DialogQueue"), dialog:get_field("dialogState")
    for _ = 1, queue:call("get_Count") do
        queue:call("Dequeue")
    end
    if state == DIALOG_STATE.FADE_IN or state == DIALOG_STATE.DISPLAY then dialog:call("doClose") end
    -- Expire pickup notices; visible_timer counts 60 per second.
    local notices = gui_manager:get_field("<refGuiChatInfoWindow>k__BackingField"):get_field("GuiChatInfoList")
    for i = 0, notices:call("get_Count") - 1 do
        local notice = notices:call("get_Item", i)
        local expiry = notice:get_field("timeOut") * 60
        if notice:get_field("visible_timer") < expiry then notice:set_field("visible_timer", expiry) end
    end
end

-- The arena set's kit, as setupArenaEquip fills it: the pouch and the bowgun ammo pouch, replaced.
local INVENTORY = enum("snow.data.ItemPouch.InventoryTypes", { "Normal", "BulletBottle" })
local ADD_ITEM_SIGNATURE = "tryAddGameItem(snow.data.ContentsIdSystem.ItemId, System.Int32)"

-- The picked set is the one whose weapon the hunter wears (no arena quest repeats a weapon across its sets):
-- read from the gear, so it also works after Reset Scripts.
local function worn_arena_set(arena_sets)
    local weapon = singleton("snow.data.EquipDataManager"):call("getEquipWeaponData"):call("get_Id")
    for _, set in ipairs(arena_sets:get_elements()) do
        if set:get_field("_WepId") == weapon then return set end
    end
end

local function refill_arena_kit(quest_manager)
    local arena_sets = quest_manager:call("getArenaQuestData", -1):get_field("_ArenaPl")   -- -1: the active quest
    local arena_set = worn_arena_set(arena_sets)
    if not arena_set then
        log_info("arena kit not refilled: no arena set has the hunter's weapon")
        return
    end
    local pouch = singleton("snow.data.DataManager"):get_field("_ItemPouch")
    for _, kit in ipairs({ { INVENTORY.Normal, "_Pouch" }, { INVENTORY.BulletBottle, "_GannerPouch" } }) do
        pouch:call("clear", kit[1])
        for _, item in ipairs(arena_set:get_field(kit[2]):get_elements()) do
            local count = item:get_field("_Num")
            if count > 0 then pouch:call(ADD_ITEM_SIGNATURE, item:get_field("_Item"), count) end
        end
    end
    log_info("arena kit refilled")
end

-- The quest counter's accept: sets the quest's reward, faints, timers and flags again from the quest data.
-- It needs a fresh identifier (the old one counts as already active), passed as the address of a slot holding it.
local ARRAY_DATA_OFFSET = 0x20   -- where element 0 starts in a managed array of references
local function accept_again(quest_manager)
    local identifier = sdk.create_instance("snow.LobbyManager.QuestIdentifier")
    local array = sdk.create_managed_array("System.Object", 1)   -- a typed array throws
    array[0] = identifier
    if array:read_qword(ARRAY_DATA_OFFSET) ~= identifier:get_address() then error("unexpected array layout") end
    local slot = array:get_address() + ARRAY_DATA_OFFSET
    identifier:call("reset(System.Boolean)", true)
    quest_manager:call("makeQuestIdentifierParam(snow.LobbyManager.QuestIdentifier, snow.quest.QuestData)",
        slot, quest_manager:call("getActiveQuestData"))
    quest_manager:call("questActivateSub(snow.LobbyManager.QuestIdentifier)", slot)
end

-- What the quest board and a normal depart do. Stops at the first step that fails.
local function reload_quest()
    local game_manager = singleton("snow.SnowGameManager")
    local reloaded = try("reload", function()
        local quest_manager = singleton("snow.QuestManager")
        accept_again(quest_manager)
        quest_manager:call("preInitQuestParam")
        quest_manager:call("initQuestParam")
        local full_time = quest_manager:get_field("_QuestMaxTimeMin") * 60.0
        if full_time > 0 then   -- 0: no time limit (Tours)
            quest_manager:set_field("_QuestTimerSec", full_time)
            quest_manager:set_field("_QuestJoinTime", full_time)
        end
        try("clear_leftover_ui", clear_leftover_ui)
        if is_arena_counter_quest(quest_manager) then try("refill_arena_kit", refill_arena_kit, quest_manager) end
        quest_manager:set_field("_QuestStatus", QUEST_STATUS.Ready)
        -- internalJump(Quest) is the village -> quest transition, so pretend to be in the village.
        game_manager:call("set_CurrentStatus", GAME_STATUS.Village)
        game_manager:call("internalJump", GAME_STATUS.Quest)
    end)
    if not reloaded then try_call(game_manager, "set_CurrentStatus", GAME_STATUS.Quest) end
    return reloaded
end

local changes = {}   -- what the cleanup reset, for the log
local function set_and_record(object, field, value)
    local old_value = object:get_field(field)
    if old_value == value then return false end
    object:set_field(field, value)
    changes[#changes + 1] = field .. " " .. tostring(old_value) .. "->" .. tostring(value)
    return true
end

-- What a village trip resets but a reload doesn't.
local function cleanup_after_reload()
    changes = {}
    try("clear_leftover_ui", clear_leftover_ui)
    try("reset_end_mark", function()   -- set by the abandon's stamp
        set_and_record(singleton("snow.gui.GuiManager"), "<isEndMarkMenu>k__BackingField", false)
    end)
    try("reset_revival_flag", function()   -- turned off by a failed quest
        set_and_record(singleton("snow.CameraManager"), "_IsCanPlayerRevival", true)
    end)
    try("clear_endemic_pouch", function()   -- carried endemic life (Aurortle etc.)
        local pouch = singleton("snow.data.DataManager"):get_field("<Ec_ItemPouch>k__BackingField")
        for slot_number, slot in ipairs(pouch:get_field("<InventoryDataList>k__BackingField"):get_elements()) do
            local count = slot:call("get_Count")
            if count > 0 then
                slot:call("clear")
                changes[#changes + 1] = "endemic slot " .. slot_number .. " x" .. count
            end
        end
    end)
    -- What the buddies gathered and their per-quest gathering counts.
    try("clear_buddy_pouch", function()
        local buddy_pouch = singleton("snow.data.DataManager"):get_field("_OtItemPouch")
        buddy_pouch:call("clearPouch")
        buddy_pouch:call("resetTableCount")
    end)
end

-- The update after questStart: set before it, the HUD kept showing the Spiritbird HP.
-- Fields only: calling setVital from a script corrupts memory. The game clamps the HP itself.
local function reset_spiritbird_hp()
    try("reset_spiritbird_hp", function()
        local player = singleton("snow.player.PlayerManager"):call("findMasterPlayer")
        local base_max_hp = player:call("getInitVitalMax")
        if base_max_hp <= 0 then return end   -- never set HP to 0
        local player_data = player:get_field("_refPlayerData")
        for _, field in ipairs({ "_vitalMax", "_vitalKeep", "_r_Vital" }) do
            set_and_record(player_data, field, base_max_hp)
        end
    end)
    log_info("reset | " .. (#changes > 0 and table.concat(changes, ", ") or "nothing"))
end

---- Game fade -----------------------------------------------------------------
-- The restart is covered by the game's own fade.
local GAME_FADE_OUT_SECONDS, GAME_FADE_IN_SECONDS = 0.05, 0.2

local function fade_sound_settings()   -- with _BGM false, a fade stopped the music for good
    local fade_settings = ValueType.new(type_def("snow.wwise.WwiseChangeSpaceWatcher.FadeSettings"))
    fade_settings:set_field("_BGM", true)
    fade_settings:set_field("_Environment", true)
    return fade_settings
end
local function request_game_fade_out()
    local start_alpha = ValueType.new(type_def("System.Nullable`1<System.Byte>"))   -- none: the current alpha
    singleton("snow.FadeManager"):call("requestFadeOut", GAME_FADE_OUT_SECONDS, true, fade_sound_settings(), start_alpha)
end
local function request_game_fade_in()
    singleton("snow.FadeManager"):call("requestFadeIn", GAME_FADE_IN_SECONDS, fade_sound_settings())
end

local FADE_MODE = enum("snow.FadeManager.MODE", { "FADE_OUT" })
local function is_game_black() return singleton("snow.FadeManager"):call("get_FadeAlpha") >= 255 end
local function is_game_fading_out() return singleton("snow.FadeManager"):call("get_FadeMode") == FADE_MODE.FADE_OUT end

---- Checks --------------------------------------------------------------------
local function is_online()   -- unknown counts as online
    local ok, online = try_call(singleton("snow.enemy.EnemyManager"), "get_IsQuestOnline")
    return not ok or online
end

-- A fail can become an abandon until its onQuestEnd (at the end of WaitFadeOut).
local function is_failing(quest_manager)
    return quest_manager:get_field("_QuestStatus") == QUEST_STATUS.Failed
        and quest_manager:get_field("_EndFlow") <= END_FLOW.WaitFadeOut
end

local function restart_refusal()   -- why the quest can't be restarted now; nil if it can
    local quest_manager = singleton("snow.QuestManager")
    if quest_manager:get_field("_QuestStatus") ~= QUEST_STATUS.Play and not is_failing(quest_manager) then
        return "Not in an active quest"
    end
    if is_online() then return "Only works in solo (offline) quests" end
    -- The game makes an abandon wait during the opening camera.
    local ok, in_opening = try_call(singleton("snow.CameraManager"), "get_IsQuestStartDemo")
    if ok and in_opening then return "Not during the quest's opening" end
    return nil
end

---- Restart flow --------------------------------------------------------------
-- shared by the phases

-- A failed reload after the exit was blocked: the two calls the restart blocked, so the game's abandon ends
-- as it normally does.
local function leave_for_village()
    local quest_manager = singleton("snow.QuestManager")
    if is_arena_counter_quest(quest_manager) then   -- giving their own gear back needs the hunter, gone by now
        log_info("The arena set stays on: the reload failed after the quest had ended")
    end
    quest_manager:set_field("_QuestStatus", QUEST_STATUS.Reset)   -- as the game has it at this call
    quest_manager:call("questCancel")
    singleton("snow.SnowGameManager"):call("jumpWithDark", GAME_STATUS.Village, true)
end

-- A broken restart must never stay on black or paused: fade back in, and make the exit to the village if the
-- restart had already blocked it. Before a Yes, the quest just continues.
local function fail(message)
    local failed_phase = phase
    set_phase("idle")
    restart_requested = false
    if failed_phase == "pausing" then
        question_box.unpause()
    elseif failed_phase == "asking" then
        question_box.close()
    else
        try("game fade in", request_game_fade_in)
        if failed_phase == "waiting_for_black" then try("leave for the village", leave_for_village) end
    end
    set_status(message)
end

-- From here on the quest is being restarted.
local function begin_restart()
    set_phase("ending_quest")
    fade_shortened = false
    local quest_manager = singleton("snow.QuestManager")
    local music_manager = singleton("snow.wwise.WwiseMusicManager")
    try_call(music_manager, "stopToPlayQestMusic")
    if is_failing(quest_manager) then   -- the ending continues as an abandon
        try_call(music_manager, "stopQuestJingle")   -- the fail music, playing since the fail
        quest_manager:set_field("_QuestStatus", QUEST_STATUS.Reset)
    elseif not try_call(quest_manager, "notifyReset") then
        fail("Abandon failed (details in the log)")
    end
end

-- idle

local ALREADY_PAUSED = "Not while the game is paused or asking something"

local function handle_request(ask)
    local refusal = restart_refusal()
    if refusal then
        set_status(refusal)
        return
    end
    util.status.text = ""
    if not ask then
        begin_restart()
    elseif question_box.is_paused() or question_box.is_box_open() then
        set_status(ALREADY_PAUSED)
    else
        set_phase("pausing")
    end
end

-- pausing

local function update_pausing()
    local refusal = restart_refusal()
    if refusal then   -- the quest ended before the pause applied
        fail(refusal)
    elseif question_box.is_pause_window_open() or question_box.is_box_open() then   -- the player or the game was first
        fail(ALREADY_PAUSED)
    elseif not question_box.is_paused() then
        question_box.request_pause()   -- again if needed: the game drops it at some moments
    else
        set_phase("asking")
        question_box.open()
    end
end

-- asking

local function update_asking(requested)
    local answer = requested and "yes" or question_box.poll()
    if not answer then return end
    question_box.close()
    if answer == "yes" then begin_restart() else set_phase("idle") end
end

-- ending_quest

local function update_ending_quest()
    local quest_manager = singleton("snow.QuestManager")
    local end_flow = quest_manager:get_field("_EndFlow")
    -- Replace the ending's 0.5 s fade-out with a short one, once the game has requested it.
    if not fade_shortened and end_flow == END_FLOW.WaitFadeCameraDemo then
        fade_shortened = true
        try("game fade out", request_game_fade_out)
    end
    -- Skip camera + stamp.
    if end_flow >= END_FLOW.LoadCameraDemo and end_flow < END_FLOW.WaitFadeOut then
        quest_manager:set_field("_EndFlow", END_FLOW.WaitFadeOut)
    end
end

-- From the game's jump to the village, which the restart blocks: by then the old monsters are shut down.
local function on_village_jump()
    if phase == "ending_quest" then set_phase("waiting_for_black") end
end

-- waiting_for_black

local function update_waiting_for_black()
    if not is_game_black() then
        if is_game_fading_out() then return end
        local requested = try("game fade out", request_game_fade_out)
        if requested then return end   -- a failed request isn't waited for
    end
    if reload_quest() then
        set_phase("loading_quest")
    else
        fail("Reload failed (details in the log)")   -- the quest has ended: off to the village
    end
end

-- loading_quest

-- Right before the game's questStart, so the cleanup isn't counted in the quest's time.
local function on_quest_start()
    try("clear_cart_flag", clear_cart_flag)
    if phase == "loading_quest" then cleanup_after_reload() end
end

local function update_loading_quest()
    if singleton("snow.QuestManager"):get_field("_QuestStatus") ~= QUEST_STATUS.Play then return end   -- until questStart
    set_phase("idle")
    reset_spiritbird_hp()
end

-- every phase

local function update_phase(ask)
    local requested = restart_requested
    restart_requested = false
    if requested and is_restarting() then set_status("Restart already in progress") end

    if phase == "idle" then
        if requested then handle_request(ask) end
    elseif phase == "pausing" then
        update_pausing()
    elseif phase == "asking" then
        update_asking(requested)
    elseif phase == "ending_quest" then   -- until on_village_jump
        update_ending_quest()
    elseif phase == "waiting_for_black" then
        update_waiting_for_black()
    elseif phase == "loading_quest" then
        update_loading_quest()
    end
end

---- Hooks ---------------------------------------------------------------------
sdk.hook(type_def("snow.SnowGameManager"):get_method("jumpWithDark"), function(args)
    if arg_u32(args[3]) ~= GAME_STATUS.Village then return end
    on_village_jump()
    if is_blocking_quest_exit() then return sdk.PreHookResult.SKIP_ORIGINAL end
end, nil)
sdk.hook(type_def("snow.QuestManager"):get_method("questStart"), function() on_quest_start() end, nil)

-- The abandon music, and the center popups ("Quest abandoned", "Rewards decreased").
skip_while("snow.wwise.WwiseMusicManager", "startToPlayQuestResetMusic", is_restarting)
skip_while("snow.gui.GuiCommonDialogWindow", "reqDialogWindowText", is_restarting)
skip_while("snow.QuestManager", "questCancel", is_blocking_quest_exit)   -- keeps the quest posted
skip_while("snow.QuestManager", "restorationArenaEquip", function()      -- keeps the arena set on
    return phase == "ending_quest" and is_arena_counter_quest(singleton("snow.QuestManager"))
end)

-- During a faint the game closes its windows every frame, and a closed box answers No.
skip_while("snow.gui.GuiManager", "closeForceUI", is_asking)

---- Update --------------------------------------------------------------------
local restart = {}

-- Asks for a restart (the hotkeys and menus); while asking, it answers Yes.
function restart.request() restart_requested = true end
restart.is_asking = is_asking

local STALL_SECONDS = 30   -- ending the quest and waiting for black take about a second
local last_update = os.clock()
function restart.update(ask)   -- ask: "Hold before restart"
    -- At most 0.1 s per update, so time the game spent suspended doesn't count.
    local now = os.clock()
    phase_seconds = phase_seconds + math.min(now - last_update, 0.1)
    last_update = now
    if is_blocking_quest_exit() and phase_seconds > STALL_SECONDS then
        fail("Restart timed out")
    elseif not try("restart step", update_phase, ask) and phase ~= "idle" then
        fail("Restart failed (details in the log)")
    end
end

return restart
