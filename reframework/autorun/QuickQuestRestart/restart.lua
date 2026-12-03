-- The restart: the game's abandon with its jump to the village blocked, then a reload of the quest.
-- Phases: idle -> abandoning -> [holding ->] reload -> loading -> started -> idle
-- holding ("Hold before restart"): the game's Yes/No box. Yes -> reload; No -> the village.
local util = require("QuickQuestRestart.util")
local try, try_call, singleton, type_def, enum = util.try, util.try_call, util.singleton, util.type_def, util.enum
local arg_u32, skip_while, log_info, set_status = util.arg_u32, util.skip_while, util.log_info, util.set_status

local QUEST_STATUS = enum("snow.QuestManager.Status", { "None", "Ready", "Play", "Failed", "Reset" })
local GAME_STATUS  = enum("snow.SnowGameManager.StatusType", { "Village", "Quest" })
-- 1 WaitEndTimer, 2-8 camera (3 waits for the fade-out), 9 Stamp, 10 WaitFadeOut, 15 End
local END_FLOW     = enum("snow.QuestManager.EndFlow", { "WaitFadeCameraDemo", "LoadCameraDemo", "WaitFadeOut" })
local DIALOG_STATE = enum("snow.gui.GuiCommonDialogWindow.DialogAnimState", { "FADE_IN", "DISPLAY" })

---- State ---------------------------------------------------------------------
local phase = "idle"
local restart_requested = false   -- by the hotkeys or menus; also answers Yes while holding
local hold_wanted = false         -- this restart stops at the hold box
local fade_shortened = false      -- this restart has replaced the ending's fade-out with a short one
local cleanup_after_reload        -- defined below

---- Hooks ---------------------------------------------------------------------
local function restarting() return phase ~= "idle" end
local function blocking_quest_exit() return phase == "abandoning" or phase == "holding" or phase == "reload" end

-- The abandon music, and the center popups ("Quest abandoned", "Rewards decreased").
skip_while("snow.wwise.WwiseMusicManager", "startToPlayQuestResetMusic", restarting)
skip_while("snow.gui.GuiCommonDialogWindow", "reqDialogWindowText", restarting)
skip_while("snow.QuestManager", "questCancel", blocking_quest_exit)   -- keeps the quest posted

-- The blocked jump to the village moves the restart on: by then the old monsters are shut down.
skip_while("snow.SnowGameManager", "jumpWithDark", function(args)
    if arg_u32(args[3]) ~= GAME_STATUS.Village then return false end
    if phase == "abandoning" then phase = hold_wanted and "holding" or "reload" end
    return blocking_quest_exit()
end)

-- The cleanup runs right before the game's questStart, so it isn't counted in the quest's time.
sdk.hook(type_def("snow.QuestManager"):get_method("questStart"), function()
    if phase == "loading" then
        cleanup_after_reload()
        phase = "started"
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

-- Fresh-depart values the abandon changes.
local END_FIELD_DEFAULTS = { _QuestEndTimerSec = 60.0, _QuestEndFlowTimer = 0.0,
    _EventEndSyncWaitTimer = 0.0, _ResultWaitTime = 3, _ResultOkTimer = 89.5 }
local function reset_end_fields(quest_manager)
    for field, value in pairs(END_FIELD_DEFAULTS) do
        quest_manager:set_field(field, value)
    end
end

-- What a normal depart does, minus the quest board. Stops at the first step that fails.
local function reload_quest()
    local game_manager = singleton("snow.SnowGameManager")
    local reloaded = try("reload", function()
        local quest_manager = singleton("snow.QuestManager")
        quest_manager:call("preInitQuestParam")
        quest_manager:call("initQuestParam")
        reset_end_fields(quest_manager)
        local full_time = quest_manager:get_field("_QuestMaxTimeMin") * 60.0
        if full_time > 0 then   -- 0: no time limit (Tours)
            quest_manager:set_field("_QuestTimerSec", full_time)
            quest_manager:set_field("_QuestJoinTime", full_time)
        end
        try("clear_leftover_ui", clear_leftover_ui)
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
    try("reset_faints", function()
        local quest_manager = singleton("snow.QuestManager")
        set_and_record(quest_manager, "_DeathNum", 0)
        set_and_record(quest_manager, "_RemMoney", quest_manager:get_field("_StartRemMoney"))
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
local function request_game_fade_out(from_black)   -- from_black: black at once, not from the current alpha
    local start_alpha = ValueType.new(type_def("System.Nullable`1<System.Byte>"))   -- none: the current alpha
    if from_black then
        start_alpha:set_field("_HasValue", true)
        start_alpha:set_field("_Value", 255)
    end
    singleton("snow.FadeManager"):call("requestFadeOut", GAME_FADE_OUT_SECONDS, true, fade_sound_settings(), start_alpha)
end
local function request_game_fade_in()
    singleton("snow.FadeManager"):call("requestFadeIn", GAME_FADE_IN_SECONDS, fade_sound_settings())
end

-- The reload and the hold box wait for black, asking again whenever the game isn't fading out.
local FADE_MODE = enum("snow.FadeManager.MODE", { "FADE_OUT", "FINISH" })
local function ensure_game_black()   -- true once the game's fade is fully black (or can't be)
    local fade_manager = singleton("snow.FadeManager")
    if fade_manager:call("get_FadeAlpha") >= 255 then return true end
    if fade_manager:call("get_FadeMode") == FADE_MODE.FADE_OUT then return false end
    local requested = try("game fade out", request_game_fade_out)
    return not requested   -- a failed request isn't waited for
end

---- Hold box ------------------------------------------------------------------
-- Opens where the jump to the village is blocked: the old quest has ended, nothing is reloaded.
-- The game has input off while the quest status is Reset: under the box the status is None.
-- The box doesn't hold its text: it needs a string that is never freed (a Lua string crashed).
local HOLD_TEXT = "Start the quest?"
local HOLD_TEXT_KEPT = sdk.create_managed_string(HOLD_TEXT):add_ref_permanent()
local HOLD_BOX_LAYER = 58   -- SaveCheck, above the game's fade (55)
local OPEN_YN_SIGNATURE = "setOpenYNInfo(System.String, snow.gui.GuiManager.YNInfoUIState, "
    .. "snow.gui.SnowGuiCommonUtility.Segment, System.Boolean, System.Boolean, snow.quest.QuestData, System.Guid, System.Single)"
local YN_STATE   = enum("snow.gui.GuiManager.YNInfoUIState", { "SELECT_YES" })
local YN_RESULT  = enum("snow.gui.GuiManager.YNInfoResult", { "Yes", "No" })
local hold_box = nil   -- nil, "open" or "failed" (the restart key and combo still answer Yes)
-- Input is also off while the fade is fading out or fully black: under the box it is held at
-- alpha 254, by a very slow fade-in stopped (FINISH) once it has moved.
local NEAR_BLACK_FADE_SECONDS = 600.0

local function open_hold_box()   -- over the game's own black
    singleton("snow.QuestManager"):set_field("_QuestStatus", QUEST_STATUS.None)
    local no_guid = ValueType.new(type_def("System.Guid"))   -- no title
    singleton("snow.gui.GuiManager"):call(OPEN_YN_SIGNATURE, HOLD_TEXT_KEPT, YN_STATE.SELECT_YES, HOLD_BOX_LAYER,
        false, false, nil, no_guid, 0.0)
    singleton("snow.FadeManager"):call("requestFadeIn", NEAR_BLACK_FADE_SECONDS, fade_sound_settings())
end

local function close_hold_box()
    local gui_manager = singleton("snow.gui.GuiManager")
    if gui_manager:call("isOpenYNInfo") then gui_manager:call("closeYNInfo") end
end

-- Yes, No or None (YNInfoResult): the game's own box update, with the player's bindings.
local function hold_box_result()
    local fade_manager = singleton("snow.FadeManager")
    if fade_manager:call("get_FadeAlpha") < 255 and fade_manager:call("get_FadeMode") ~= FADE_MODE.FINISH then
        fade_manager:call("set_FadeMode", FADE_MODE.FINISH)   -- stopped at 255, it'd stay fully black (no input)
    end
    return singleton("snow.gui.GuiManager"):call("updateYNInfoWindow", 0)
end

---- Restart steps -------------------------------------------------------------
local function cancel(message)
    phase = "idle"
    try("game fade in", request_game_fade_in)
    set_status(message)
end

-- The hold's No: the two calls the restart blocked, so the game's abandon ends as it normally does.
local function leave_for_village()
    local quest_manager = singleton("snow.QuestManager")
    reset_end_fields(quest_manager)
    quest_manager:set_field("_QuestStatus", QUEST_STATUS.Reset)   -- as the game has it at this call
    quest_manager:call("questCancel")
    singleton("snow.SnowGameManager"):call("jumpWithDark", GAME_STATUS.Village, true)
end

-- Reset Scripts during a hold leaves the ended quest under the box: the next load answers No.
local function finish_leftover_hold()
    local gui_manager = singleton("snow.gui.GuiManager")
    if not gui_manager:call("isOpenYNInfo") then return end
    local window = gui_manager:call("get_refGuiCommonYNInfoWindow")
    if window:get_field("_YNInfoText"):call("get_Message") ~= HOLD_TEXT then return end   -- the game's own
    gui_manager:call("closeYNInfo")
    leave_for_village()
    log_info("Left the quest a hold kept waiting at Reset Scripts")
end

local function update_holding()
    local result = nil
    if hold_box == "open" then
        local ok, value = try("hold box input", hold_box_result)
        if ok then result = value end
    elseif not hold_box and ensure_game_black() then
        hold_box = try("open hold box", open_hold_box) and "open" or "failed"
    end
    local yes = restart_requested or result == YN_RESULT.Yes
    restart_requested = false
    if not yes and result ~= YN_RESULT.No then return end

    -- Fully black again at once: the stage shows through the near-black.
    if hold_box == "open" then try("close hold box", close_hold_box) end
    try("game black", request_game_fade_out, true)
    if yes then
        phase = "reload"
        return
    end
    phase = "idle"   -- before the calls: they are no longer blocked
    if not try("leave for the village", leave_for_village) then
        cancel("Leaving failed (details in the log)")
    end
end

local function is_online()   -- unknown counts as online
    local ok, online = try_call(singleton("snow.enemy.EnemyManager"), "get_IsQuestOnline")
    return not ok or online
end

local function start_restart(hold_enabled)
    if phase ~= "idle" then
        set_status("Restart already in progress")
        return
    end
    local quest_manager = singleton("snow.QuestManager")
    local quest_status = quest_manager:get_field("_QuestStatus")
    -- A fail can become an abandon until its onQuestEnd (at the end of WaitFadeOut).
    local failing = quest_status == QUEST_STATUS.Failed
        and quest_manager:get_field("_EndFlow") <= END_FLOW.WaitFadeOut
    if quest_status ~= QUEST_STATUS.Play and not failing then
        set_status("Not in an active quest")
        return
    end
    if is_online() then
        set_status("Only works in solo (offline) quests")
        return
    end
    -- The game makes an abandon wait during the opening camera.
    if select(2, try_call(singleton("snow.CameraManager"), "get_IsQuestStartDemo")) then
        set_status("Not during the quest's opening")
        return
    end

    phase = "abandoning"
    hold_wanted = hold_enabled
    hold_box = nil
    fade_shortened = false
    util.status.text = ""
    local music_manager = singleton("snow.wwise.WwiseMusicManager")
    try_call(music_manager, "stopToPlayQestMusic")
    if failing then   -- the ending continues as an abandon
        try_call(music_manager, "stopQuestJingle")   -- the fail music, playing since the fail
        quest_manager:set_field("_QuestStatus", QUEST_STATUS.Reset)
    elseif not try_call(quest_manager, "notifyReset") then
        cancel("Abandon failed (details in the log)")
    end
end

-- One step per update. The hooks above also move the phase on.
local function step(hold_enabled)
    if restart_requested and phase ~= "holding" then   -- while holding, it answers Yes
        restart_requested = false
        start_restart(hold_enabled)   -- mid-restart, this reports "Restart already in progress"
    end

    if phase == "abandoning" then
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
            phase = "loading"
            if not reload_quest() then
                cancel("Reload failed (details in the log)")
            end
        end

    elseif phase == "holding" then
        update_holding()

    elseif phase == "started" then   -- the update after questStart
        phase = "idle"
        reset_spiritbird_hp()
    end
end

-- A broken restart must never stay on black: fade back in, and make the exit to the village if the
-- restart had already blocked it.
local function fail(message)
    local exit_blocked = phase == "holding" or phase == "reload"
    cancel(message)
    if exit_blocked then try("leave for the village", leave_for_village) end
end

local STALL_SECONDS = 30   -- the black phases take about a second
local watched_phase, phase_seconds, last_update = phase, 0, os.clock()
local function update_restart(hold_enabled)
    -- At most 0.1 s per update, so time the game spent suspended doesn't count.
    local now = os.clock()
    phase_seconds = phase == watched_phase and phase_seconds + math.min(now - last_update, 0.1) or 0
    watched_phase, last_update = phase, now
    local black_phase = phase == "abandoning" or phase == "reload" or phase == "loading"
    if black_phase and phase_seconds > STALL_SECONDS then
        fail("Restart timed out")
    elseif not try("restart step", step, hold_enabled) and phase ~= "idle" then
        fail("Restart failed (details in the log)")
    end
end

local restart = {}

-- Asks for a restart (the hotkeys and menus); while holding, it answers Yes.
function restart.request() restart_requested = true end
function restart.is_holding() return phase == "holding" end
restart.update = update_restart
restart.finish_leftover_hold = finish_leftover_hold

return restart
