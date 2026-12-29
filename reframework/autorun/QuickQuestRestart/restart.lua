-- The restart: the game's abandon with its jump to the village blocked, then a reload of the quest.
-- Phases: idle -> [pausing -> asking ->] abandoning -> reload -> loading -> idle
-- pausing, asking ("Hold before restart"): the question over the paused quest. No -> idle: the quest, or the ending
-- of a failed one, continues where it was.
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
local phase = "idle"
local restart_requested = false   -- by the hotkeys or menus; also answers Yes while asking
local fade_shortened = false      -- this restart has replaced the ending's fade-out with a short one
local cleanup_after_reload        -- defined below

---- Hooks ---------------------------------------------------------------------
local function is_asking() return phase == "pausing" or phase == "asking" end   -- the quest is untouched
local function restarting() return phase ~= "idle" and not is_asking() end
local function blocking_quest_exit() return phase == "abandoning" or phase == "reload" end

-- The abandon music, and the center popups ("Quest abandoned", "Rewards decreased").
skip_while("snow.wwise.WwiseMusicManager", "startToPlayQuestResetMusic", restarting)
skip_while("snow.gui.GuiCommonDialogWindow", "reqDialogWindowText", restarting)
skip_while("snow.QuestManager", "questCancel", blocking_quest_exit)   -- keeps the quest posted

-- The blocked jump to the village moves the restart on: by then the old monsters are shut down.
skip_while("snow.SnowGameManager", "jumpWithDark", function(args)
    if arg_u32(args[3]) ~= GAME_STATUS.Village then return false end
    if phase == "abandoning" then phase = "reload" end
    return blocking_quest_exit()
end)

-- Arena counter quests: departing from the counter puts on the picked arena set and its item kit
-- (setupArenaEquip), and the quest's end gives the hunter's own gear and pouch back (restorationArenaEquip).
-- The abandon would do that too, so a restart skips it: the arena set stays on and the reload refills the kit.
-- Calling setupArenaEquip again instead crashed: it needs the counter screen's loaded equipment.
local function is_arena_counter_quest(quest_manager)
    return quest_manager:call("isArenaCounterQuest")
        and quest_manager:get_field("_ArenaEquipKeep") ~= nil   -- the arena set is on (own gear kept aside)
end

skip_while("snow.QuestManager", "restorationArenaEquip", function()
    return phase == "abandoning" and is_arena_counter_quest(singleton("snow.QuestManager"))
end)

-- During a faint the game closes its windows every frame, and a closed box answers No.
skip_while("snow.gui.GuiManager", "closeForceUI", is_asking)

-- Restarting right after a faint leaves this on, and the next quest's followers warp non-stop.
local function clear_cart_flag()
    singleton("snow.CameraManager"):set_field("_IsTransportNekotaku", false)
end

-- The cleanup runs right before the game's questStart, so it isn't counted in the quest's time.
sdk.hook(type_def("snow.QuestManager"):get_method("questStart"), function()
    try("clear_cart_flag", clear_cart_flag)
    if phase == "loading" then
        cleanup_after_reload()
    end
end, nil)

---- Reload and cleanup --------------------------------------------------------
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
function cleanup_after_reload()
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

-- The reload waits for black, asking again whenever the game isn't fading out.
local FADE_MODE = enum("snow.FadeManager.MODE", { "FADE_OUT" })
local function ensure_game_black()   -- true once the game's fade is fully black (or can't be)
    local fade_manager = singleton("snow.FadeManager")
    if fade_manager:call("get_FadeAlpha") >= 255 then return true end
    if fade_manager:call("get_FadeMode") == FADE_MODE.FADE_OUT then return false end
    local requested = try("game fade out", request_game_fade_out)
    return not requested   -- a failed request isn't waited for
end

---- Restart steps -------------------------------------------------------------
local function cancel(message)
    phase = "idle"
    try("game fade in", request_game_fade_in)
    set_status(message)
end

-- A failed reload after the exit was blocked: the two calls the restart blocked, so the game's abandon ends
-- as it normally does.
local function leave_for_village()
    local quest_manager = singleton("snow.QuestManager")
    if is_arena_counter_quest(quest_manager) then   -- giving the own gear back needs the hunter, gone by now
        log_info("The arena set stays on: the reload failed after the quest had ended")
    end
    quest_manager:set_field("_QuestStatus", QUEST_STATUS.Reset)   -- as the game has it at this call
    quest_manager:call("questCancel")
    singleton("snow.SnowGameManager"):call("jumpWithDark", GAME_STATUS.Village, true)
end

local function is_online()   -- unknown counts as online
    local ok, online = try_call(singleton("snow.enemy.EnemyManager"), "get_IsQuestOnline")
    return not ok or online
end

-- A fail can become an abandon until its onQuestEnd (at the end of WaitFadeOut).
local function is_failing(quest_manager)
    return quest_manager:get_field("_QuestStatus") == QUEST_STATUS.Failed
        and quest_manager:get_field("_EndFlow") <= END_FLOW.WaitFadeOut
end

local function can_restart()   -- tells the player why not
    local quest_manager = singleton("snow.QuestManager")
    if quest_manager:get_field("_QuestStatus") ~= QUEST_STATUS.Play and not is_failing(quest_manager) then
        set_status("Not in an active quest")
        return false
    end
    if is_online() then
        set_status("Only works in solo (offline) quests")
        return false
    end
    -- The game makes an abandon wait during the opening camera.
    local ok, in_opening = try_call(singleton("snow.CameraManager"), "get_IsQuestStartDemo")
    if ok and in_opening then
        set_status("Not during the quest's opening")
        return false
    end
    return true
end

local function abandon()
    local quest_manager = singleton("snow.QuestManager")
    phase = "abandoning"
    fade_shortened = false
    local music_manager = singleton("snow.wwise.WwiseMusicManager")
    try_call(music_manager, "stopToPlayQestMusic")
    if is_failing(quest_manager) then   -- the ending continues as an abandon
        try_call(music_manager, "stopQuestJingle")   -- the fail music, playing since the fail
        quest_manager:set_field("_QuestStatus", QUEST_STATUS.Reset)
    elseif not try_call(quest_manager, "notifyReset") then
        cancel("Abandon failed (details in the log)")
    end
end

-- A broken restart must never stay on black or paused: fade back in, and make the exit to the village if the
-- restart had already blocked it. Before a Yes, the quest just continues.
local function fail(message)
    if is_asking() then
        if phase == "asking" then question_box.close() else question_box.unpause() end
        phase = "idle"
        set_status(message)
        return
    end
    local exit_blocked = phase == "reload"
    cancel(message)
    if exit_blocked then try("leave for the village", leave_for_village) end
end

local ALREADY_PAUSED = "Not while the game is paused or asking something"

local function start_restart(ask)
    if not can_restart() then return end
    util.status.text = ""
    if not ask then
        abandon()
    elseif question_box.is_paused() or question_box.is_box_open() then
        set_status(ALREADY_PAUSED)
    else
        phase = "pausing"
    end
end

local function update_pausing()
    if not can_restart() then   -- the quest ended before the pause applied
        phase = "idle"
        question_box.unpause()
    elseif question_box.is_pause_window_open() or question_box.is_box_open() then   -- the player or the game was first
        fail(ALREADY_PAUSED)
    elseif not question_box.is_paused() then
        question_box.request_pause()   -- again if needed: the game drops it at some moments
    else
        phase = "asking"
        question_box.open()
    end
end

local function update_asking(requested)
    local answer = requested and "yes" or question_box.poll()
    if not answer then return end
    question_box.close()
    phase = "idle"
    if answer == "yes" then abandon() end
end

-- One step per update. The hooks above also move the phase on.
local function step(hold_enabled)
    local requested = restart_requested
    restart_requested = false
    if requested and restarting() then set_status("Restart already in progress") end

    if phase == "idle" then
        if requested then start_restart(hold_enabled) end

    elseif phase == "pausing" then
        update_pausing()

    elseif phase == "asking" then
        update_asking(requested)

    elseif phase == "abandoning" then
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

    elseif phase == "reload" then   -- once the game's fade is black
        if ensure_game_black() then
            if reload_quest() then
                phase = "loading"
            else
                fail("Reload failed (details in the log)")   -- the quest has ended: off to the village
            end
        end

    elseif phase == "loading" then
        if singleton("snow.QuestManager"):get_field("_QuestStatus") == QUEST_STATUS.Play then   -- questStart has run
            phase = "idle"
            reset_spiritbird_hp()
        end
    end
end

local STALL_SECONDS = 30   -- the black phases take about a second
local watched_phase, phase_seconds, last_update = phase, 0, os.clock()
local function update_restart(hold_enabled)
    -- At most 0.1 s per update, so time the game spent suspended doesn't count.
    local now = os.clock()
    phase_seconds = phase == watched_phase and phase_seconds + math.min(now - last_update, 0.1) or 0
    watched_phase, last_update = phase, now
    local black_phase = phase == "abandoning" or phase == "reload"
    if black_phase and phase_seconds > STALL_SECONDS then
        fail("Restart timed out")
    elseif not try("restart step", step, hold_enabled) and phase ~= "idle" then
        fail("Restart failed (details in the log)")
    end
end

local restart = {}

-- Asks for a restart (the hotkeys and menus); while asking, it answers Yes.
function restart.request() restart_requested = true end
restart.is_asking = is_asking
restart.update = update_restart

return restart
