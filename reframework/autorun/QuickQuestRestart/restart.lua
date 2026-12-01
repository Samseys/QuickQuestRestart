-- Quick Quest Restart: the restart. The game's abandon (which restores the depart state) with its
-- jump to the village blocked, then a reload of the quest.
-- Phases (one restart step each; see update_restart):
--   idle -> abandoning -> reload -> loading -> loaded -> cleanup -> start -> idle
-- With "Hold before restart", loaded -> holding: the game's Yes/No box. Yes goes on to cleanup;
-- No -> declined -> leaving -> idle, abandoning the started quest to the village.
local util = require("QuickQuestRestart.util")
local try, singleton, type_def, enum = util.try, util.singleton, util.type_def, util.enum
local arg_u32, skip_while, log_info, set_status = util.arg_u32, util.skip_while, util.log_info, util.set_status

local QUEST_STATUS = enum("snow.QuestManager.Status", { "Ready", "Play", "Failed", "Reset" })
local GAME_STATUS  = enum("snow.SnowGameManager.StatusType", { "Village", "Quest" })
-- 1 WaitEndTimer, 2-8 camera (monsters shut down from LoadCameraDemo), 9 Stamp, 10 WaitFadeOut, 15 End
local END_FLOW     = enum("snow.QuestManager.EndFlow", { "LoadCameraDemo", "WaitFadeOut", "End" })
local DIALOG_STATE = enum("snow.gui.GuiCommonDialogWindow.DialogAnimState", { "FADE_IN", "DISPLAY" })
local MUTE_STATE   = enum("snow.wwise.WwiseMixManager.BuckgroundMute", { "Active", "Inactive" })
local QUEST_START_LOAD = enum("snow.RistrictType", { "QuestStartLoad" }).QuestStartLoad

---- State ---------------------------------------------------------------------
local phase = "idle"
local restart_requested = false   -- by the hotkeys or menus; also answers Yes while holding
local releasing_start = false     -- the mod is calling questStart itself
local quest_end_ran = false       -- onQuestEnd ran

-- The phases where the reloaded quest's questStart is held back (the mod calls it in start).
local START_HELD_PHASES = { loading = true, loaded = true, holding = true, cleanup = true, start = true }
local function holding_back_start() return START_HELD_PHASES[phase] and not releasing_start end

---- Black screen + mute -------------------------------------------------------
local BLACK_FADE_IN, BLACK_FADE_OUT, BLACK_AFTER_START = 0.12, 0.3, 0.5
local black = { active = false, shown_at = 0, fade_out_at = nil, muted = false }

local function show_black_screen()
    black.active, black.shown_at, black.fade_out_at = true, os.clock(), nil
end

local function fade_out_black_screen(delay)
    if black.active and not black.fade_out_at then black.fade_out_at = os.clock() + delay end
end

re.on_frame(function()   -- render thread: drawing only
    if not black.active then return end
    local now = os.clock()
    local fade_out = black.fade_out_at and (now - black.fade_out_at) / BLACK_FADE_OUT or 0
    if fade_out >= 1 then
        black.active = false
        return
    end
    local opacity = math.min(1, (now - black.shown_at) / BLACK_FADE_IN, 1 - fade_out)
    local size = imgui.get_display_size()
    draw.filled_rect(0, 0, size.x, size.y, math.floor(opacity * 255 + 0.5) << 24)
end)

-- Muted during the whole restart, with the Wwise state behind the game's "mute in background" option
-- (the option itself is untouched). Set every frame: the game resets it on focus.
local set_wwise_state  = type_def("via.wwise.WwiseManager"):get_method("setStateWithSave(System.UInt32, System.UInt32)")
local has_focus_method = type_def("via.Application"):get_method("get_HasFocus")
local function update_mute()
    local mute = phase ~= "idle"
    if not mute and not black.muted then return end
    local mix_manager = singleton("snow.wwise.WwiseMixManager")
    local option_mutes = mix_manager:get_field("_BackgroundMute") and not has_focus_method:call(nil)
    local state_type = (mute or option_mutes) and MUTE_STATE.Inactive or MUTE_STATE.Active
    for _, data in ipairs(mix_manager:get_field("_SettingsData"):get_field("_BuckgroundMuteMixData"):get_elements()) do
        if data:get_field("_Type") == state_type then
            local state = data:get_field("_MixState")
            set_wwise_state:call(nil, state:call("get_StateGroupId"), state:call("get_StateId"))
        end
    end
    black.muted = mute
end
re.on_script_reset(function()
    black.active = false
    phase = "idle"
    try("unmute", update_mute)
end)

---- Hooks ---------------------------------------------------------------------
local function restarting() return phase ~= "idle" end
local function blocking_quest_exit() return phase == "abandoning" or phase == "reload" end

-- Abandon/return/fail music, and the center popups ("Quest abandoned", "Rewards decreased").
for _, name in ipairs({ "startToPlayQuestResetMusic", "startToPlayQuestReturnMusic", "startToPlayQuestFailMusic" }) do
    skip_while("snow.wwise.WwiseMusicManager", name, restarting)
end
skip_while("snow.gui.GuiCommonDialogWindow", "reqDialogWindowText", restarting)
skip_while("snow.QuestManager", "questCancel", blocking_quest_exit)   -- keeps the quest posted

-- Blocking the abandon's jump to the village moves the restart on to the reload: by then the old
-- monsters are shut down (reloading earlier left them running, crashing in pathfinding).
for _, signature in ipairs({ "jumpWithDark(snow.SnowGameManager.StatusType, System.Boolean)",
        "jumpWithFade(snow.SnowGameManager.StatusType)", "jump(snow.SnowGameManager.StatusType)" }) do
    skip_while("snow.SnowGameManager", signature, function(args)
        if arg_u32(args[3]) ~= GAME_STATUS.Village then return false end
        if phase == "leaving" then   -- the hold's No
            phase = "idle"
            return false
        end
        if phase == "abandoning" then phase = "reload" end
        return blocking_quest_exit()
    end)
end

-- onQuestEnd restores the depart backups only if the status is Reset: until then a fail can still
-- become an abandon.
sdk.hook(type_def("snow.QuestManager"):get_method("onQuestEnd"), function() quest_end_ran = true end, nil)
-- The reloaded quest's questStart (its intro) is held back and called by the mod after its cleanup
-- and the hold, so the cleanup's frame isn't counted in the quest's time.
sdk.hook(type_def("snow.QuestManager"):get_method("questStart"), function()
    if holding_back_start() then
        if phase == "loading" then phase = "loaded" end   -- the game calls it once the load finishes
        return sdk.PreHookResult.SKIP_ORIGINAL
    end
    quest_end_ran = false
end, nil)
-- The game lifts its quest-load freeze with questStart. While questStart is held back the freeze
-- stays, as on a normal depart: a live player before the quest's start crashed the game.
skip_while("snow.UpdateAndDrawRistrictManager", "requestBreakRistrict", function(args)
    return holding_back_start() and arg_u32(args[3]) == QUEST_START_LOAD
end)
local function unfreeze_world()
    singleton("snow.UpdateAndDrawRistrictManager"):call("requestBreakRistrict", QUEST_START_LOAD)
end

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
local internal_jump_method = type_def("snow.SnowGameManager"):get_method("internalJump(snow.SnowGameManager.StatusType)")

-- What a normal depart does, minus the quest board.
local function reload_quest(quest_manager, game_manager)
    try("preInitQuestParam", quest_manager.call, quest_manager, "preInitQuestParam")
    try("initQuestParam", quest_manager.call, quest_manager, "initQuestParam")
    try("reset_clock", function()
        for field, value in pairs(END_FIELD_DEFAULTS) do
            quest_manager:set_field(field, value)
        end
        local full_time = quest_manager:get_field("_QuestMaxTimeMin") * 60.0
        if full_time <= 0 then return end   -- no time limit (Tours)
        quest_manager:set_field("_QuestTimerSec", full_time)
        quest_manager:set_field("_QuestJoinTime", full_time)
    end)
    try("clear_leftover_ui", clear_leftover_ui)
    try("set quest status", quest_manager.set_field, quest_manager, "_QuestStatus", QUEST_STATUS.Ready)
    -- internalJump(Quest) is the village -> quest transition, so pretend to be in the village.
    try("set game status", game_manager.call, game_manager, "set_CurrentStatus", GAME_STATUS.Village)
    local jumped = try("internalJump", internal_jump_method.call, internal_jump_method, game_manager, GAME_STATUS.Quest)
    if not jumped then
        try("restore game status", game_manager.call, game_manager, "set_CurrentStatus", GAME_STATUS.Quest)
    end
    return jumped
end

local changes = {}   -- what the cleanup reset, for the log
local function set_and_record(object, field, value)
    local old_value = object:get_field(field)
    if old_value == value then return false end
    object:set_field(field, value)
    changes[#changes + 1] = field .. " " .. tostring(old_value) .. "->" .. tostring(value)
    return true
end

-- What a village trip resets but a reload doesn't. Runs an update before questStart, so it isn't
-- counted in the quest's time, and not on the update the load finishes (changing the player then
-- crashed the game).
local function cleanup_after_reload(quest_manager)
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
        set_and_record(quest_manager, "_DeathNum", 0)
        set_and_record(quest_manager, "_RemMoney", quest_manager:get_field("_StartRemMoney"))
    end)
end

-- After questStart: set before it, the HUD kept showing the Spiritbird HP.
local function reset_spiritbird_hp()
    try("reset_spiritbird_hp", function()
        local player = singleton("snow.player.PlayerManager"):call("findMasterPlayer")
        local base_max_hp = player:call("getInitVitalMax")
        if base_max_hp <= 0 then return end   -- never set HP to 0
        local player_data = player:get_field("_refPlayerData")
        local changed = false
        for _, field in ipairs({ "_vitalMax", "_vitalKeep", "_r_Vital" }) do
            if set_and_record(player_data, field, base_max_hp) then changed = true end
        end
        -- The current HP too: above the max, the HUD drew a long green bar until the game clamped it.
        if changed then
            player_data:call("setVital(System.Single)", base_max_hp + 0.0)
            changes[#changes + 1] = "vital=" .. base_max_hp
        end
    end)
    log_info("reset | " .. (#changes > 0 and table.concat(changes, ", ") or "nothing"))
end

---- Game fade -----------------------------------------------------------------
local GAME_FADE_SECONDS = 0.2
local REQUEST_FADE_OUT = "requestFadeOut(System.Single, System.Boolean, "
    .. "snow.wwise.WwiseChangeSpaceWatcher.FadeSettings, System.Nullable`1<System.Byte>)"
local REQUEST_FADE_IN = "requestFadeIn(System.Single, snow.wwise.WwiseChangeSpaceWatcher.FadeSettings)"

local function fade_sound_settings()   -- with _BGM false, a fade stopped the music for good
    local fade_settings = ValueType.new(type_def("snow.wwise.WwiseChangeSpaceWatcher.FadeSettings"))
    fade_settings:set_field("_BGM", true)
    fade_settings:set_field("_Environment", true)
    return fade_settings
end
local function request_game_fade_out()
    local start_alpha = ValueType.new(type_def("System.Nullable`1<System.Byte>"))   -- none: from the current alpha
    singleton("snow.FadeManager"):call(REQUEST_FADE_OUT, GAME_FADE_SECONDS, true, fade_sound_settings(), start_alpha)
end
local function request_game_fade_in(seconds)
    singleton("snow.FadeManager"):call(REQUEST_FADE_IN, seconds or GAME_FADE_SECONDS, fade_sound_settings())
end

-- The game fades the loaded stage in on its own, once; the hold keeps it black and replays it.
local held_fade_in_seconds = nil
skip_while("snow.FadeManager", "requestFadeIn", function(args)
    if phase ~= "holding" then return false end
    held_fade_in_seconds = sdk.to_float(args[3])
    return true
end)

-- The reload and the hold box wait for the game's own black (a restart during the last one's
-- fade-in would load the stage on screen). The fade-out is requested again whenever the game isn't
-- fading out, so another fade request can't leave it waiting.
local FADE_MODE = enum("snow.FadeManager.MODE", { "FADE_OUT" })
local function ensure_game_black()   -- true once the game's fade is fully black (or can't be)
    local fade_manager = singleton("snow.FadeManager")
    if not fade_manager or fade_manager:call("get_FadeAlpha") >= 255 then return true end
    if fade_manager:call("get_FadeMode") == FADE_MODE.FADE_OUT then return false end
    local requested = try("game fade out", request_game_fade_out)
    return not requested   -- a failed request isn't waited for
end

---- Hold box ------------------------------------------------------------------
-- The hold sits between the reloaded quest's load and its start (holding mid-abandon instead
-- corrupted the game's memory). The world stays under the game's quest-load freeze, which doesn't
-- stop the GUI, fade or sound.
local HOLD_TEXT = "Start the quest?"
local HOLD_BOX_LAYER = 58   -- SaveCheck, above the game's fade (55)
local OPEN_YN_SIGNATURE = "setOpenYNInfo(System.String, snow.gui.GuiManager.YNInfoUIState, "
    .. "snow.gui.SnowGuiCommonUtility.Segment, System.Boolean, System.Boolean, snow.quest.QuestData, System.Guid, System.Single)"
local YN_STATE   = enum("snow.gui.GuiManager.YNInfoUIState", { "SELECT_YES", "SELECT_NO" })
local YN_RESULT  = enum("snow.gui.GuiManager.YNInfoResult", { "Yes", "No" })
-- Until the quest starts, the box only gets hover from the game, so buttons are read from the pad's
-- system channel and clicks from the mouse. Decide and Cancel are swapped there unless _IsADecide.
local SYS_BUTTON = enum("snow.Pad.Button", { "Decide", "Cancel", "LL", "LR", "ELL", "ELR" })
local SYS_LEFT, SYS_RIGHT = SYS_BUTTON.LL | SYS_BUTTON.ELL, SYS_BUTTON.LR | SYS_BUTTON.ELR
local MOUSE_LEFT = enum("via.hid.MouseButton", { "L" }).L
local mouse_device_method  = type_def("via.hid.Mouse"):get_method("get_Device")
local mouse_clicked_method = type_def("via.hid.MouseDevice"):get_method("isTrigger")   -- this frame
local hold_box = nil   -- nil, "open" or "failed" (the restart key and combo still answer Yes)

local function open_hold_box()
    local no_guid = ValueType.new(type_def("System.Guid"))   -- no title
    -- Through the object: the same call through a method definition crashed the game.
    singleton("snow.gui.GuiManager"):call(OPEN_YN_SIGNATURE, HOLD_TEXT, YN_STATE.SELECT_YES, HOLD_BOX_LAYER,
        false, false, nil, no_guid, 0.0)
end

local function close_hold_box()
    local gui_manager = singleton("snow.gui.GuiManager")
    if gui_manager:call("isOpenYNInfo") then gui_manager:call("closeYNInfo") end
end

-- Yes, No or None (YNInfoResult). The box's own update still moves the selection on hover.
local function hold_box_result()
    local gui_manager = singleton("snow.gui.GuiManager")
    local result = gui_manager:call("updateYNInfoWindow(System.UInt32)", 0)
    if result == YN_RESULT.Yes or result == YN_RESULT.No then return result end
    local pad = singleton("snow.Pad")
    local pressed = pad:get_field("sys"):get_field("_trg")
    local confirm, back = SYS_BUTTON.Cancel, SYS_BUTTON.Decide
    if pad:get_field("_IsADecide") then confirm, back = SYS_BUTTON.Decide, SYS_BUTTON.Cancel end
    if pressed & back ~= 0 then return YN_RESULT.No end
    if pressed & confirm ~= 0 then
        return gui_manager:call("getYNInfoSelectState") == YN_STATE.SELECT_NO and YN_RESULT.No or YN_RESULT.Yes
    end
    if mouse_clicked_method:call(mouse_device_method:call(nil), MOUSE_LEFT) then
        local cursor = gui_manager:get_field("YNCursor")
        if cursor:call("get_MouseYesCtrl"):call("isPointing") then return YN_RESULT.Yes end
        if cursor:call("get_MouseNoCtrl"):call("isPointing") then return YN_RESULT.No end
    end
    if pressed & SYS_LEFT ~= 0 then gui_manager:call("setYNInfoState", YN_STATE.SELECT_YES) end
    if pressed & SYS_RIGHT ~= 0 then gui_manager:call("setYNInfoState", YN_STATE.SELECT_NO) end
    return result
end

---- Restart steps -------------------------------------------------------------
local function release_quest_start(quest_manager)   -- with the freeze, as the game does
    releasing_start = true
    local ok = try("questStart", quest_manager.call, quest_manager, "questStart")
    try("unfreeze world", unfreeze_world)
    releasing_start = false
    return ok
end

local function cancel(message, fade_in)
    phase = "idle"
    try("unfreeze world", unfreeze_world)
    if fade_in then try("game fade in", request_game_fade_in) end
    fade_out_black_screen(0)
    set_status(message)
end

-- Reset Scripts can't close the box (GUI calls on its thread froze the game), so the next load
-- closes it and starts the held quest. (A Reset Scripts in the moments a held start has no box
-- open leaves the quest unstarted until you leave it.)
local function finish_leftover_hold(quest_manager)
    local gui_manager = singleton("snow.gui.GuiManager")
    if not gui_manager:call("isOpenYNInfo") then return end
    local window = gui_manager:call("get_refGuiCommonYNInfoWindow")
    if window:get_field("_YNInfoText"):call("get_Message") ~= HOLD_TEXT then return end   -- the game's own
    gui_manager:call("closeYNInfo")
    unfreeze_world()
    if quest_manager:get_field("_QuestStatus") == QUEST_STATUS.Ready then
        release_quest_start(quest_manager)
    end
    request_game_fade_in()
    log_info("Started the quest a hold left waiting at Reset Scripts")
end

local function update_holding(quest_manager)
    local result = nil
    if hold_box == "open" then
        local ok, value = try("hold box input", hold_box_result)
        if ok then result = value end
    elseif not hold_box and ensure_game_black() then
        hold_box = try("open hold box", open_hold_box) and "open" or "failed"
        fade_out_black_screen(0)   -- the box shows over the game's own black
    end
    local yes = restart_requested or result == YN_RESULT.Yes
    restart_requested = false
    if not yes and result ~= YN_RESULT.No then return end

    if hold_box == "open" then try("close hold box", close_hold_box) end
    fade_out_black_screen(0)
    if yes then
        phase = "cleanup"
        return
    end
    -- No: the quest starts, and is abandoned on the next update.
    phase = "declined"
    if not release_quest_start(quest_manager) then
        cancel("Quest start failed (details in the log)", true)
    end
end

local function is_online()   -- unknown counts as online
    local enemy_manager = singleton("snow.enemy.EnemyManager")
    local ok, online = try("online check", enemy_manager.call, enemy_manager, "get_IsQuestOnline")
    return not ok or online
end

local function start_restart(quest_manager)
    if phase ~= "idle" then
        set_status("Restart already in progress")
        return
    end
    local quest_status = quest_manager:get_field("_QuestStatus")
    local failing = quest_status == QUEST_STATUS.Failed and not quest_end_ran
        and quest_manager:get_field("_EndFlow") < END_FLOW.End
    if quest_status ~= QUEST_STATUS.Play and not failing then
        set_status("Not in an active quest")
        return
    end
    if is_online() then
        set_status("Only works in solo (offline) quests")
        return
    end

    phase = "abandoning"
    show_black_screen()
    util.status.text = ""
    local music_manager = singleton("snow.wwise.WwiseMusicManager")
    try("stop music", music_manager.call, music_manager, "stopToPlayQestMusic")
    if failing then   -- the ending continues as an abandon
        quest_manager:set_field("_QuestStatus", QUEST_STATUS.Reset)
    elseif not try("notifyReset", quest_manager.call, quest_manager, "notifyReset") then
        cancel("Abandon failed (details in the log)")
    end
end

-- One step per phase and update. Hooks also move the phase on: the blocked village jump
-- (abandoning -> reload, leaving -> idle) and the held-back questStart (loading -> loaded).
local function update_restart(quest_manager, game_manager, hold_enabled)
    if restart_requested and phase ~= "holding" then   -- while holding, it answers Yes
        restart_requested = false
        start_restart(quest_manager)   -- mid-restart, this reports "Restart already in progress"
    end

    if phase == "abandoning" or phase == "leaving" then   -- skip camera + stamp
        local end_flow = quest_manager:get_field("_EndFlow")
        if end_flow >= END_FLOW.LoadCameraDemo and end_flow < END_FLOW.WaitFadeOut then
            quest_manager:set_field("_EndFlow", END_FLOW.WaitFadeOut)
        end

    elseif phase == "reload" then   -- once both the overlay and the game's fade are black
        if os.clock() - black.shown_at >= BLACK_FADE_IN and ensure_game_black() then
            phase = "loading"
            if not reload_quest(quest_manager, game_manager) then
                cancel("Reload failed (details in the log)")
            end
        end

    elseif phase == "loaded" then
        -- The load finished on the last update; changing the player on that update crashed the game.
        if hold_enabled then
            phase = "holding"
            hold_box, held_fade_in_seconds = nil, nil
        else
            phase = "cleanup"
        end

    elseif phase == "holding" then
        update_holding(quest_manager)

    elseif phase == "cleanup" then   -- an update before questStart: not counted in the quest's time
        cleanup_after_reload(quest_manager)
        phase = "start"

    elseif phase == "start" then
        if not release_quest_start(quest_manager) then
            cancel("Quest start failed (details in the log)")
            return
        end
        if held_fade_in_seconds then
            try("game fade in", request_game_fade_in, held_fade_in_seconds)
            held_fade_in_seconds = nil
        end
        phase = "idle"
        fade_out_black_screen(BLACK_AFTER_START)
        reset_spiritbird_hp()

    elseif phase == "declined" then   -- the hold's No, an update after questStart
        phase = "leaving"
        if not try("notifyReset", quest_manager.call, quest_manager, "notifyReset") then
            cancel("Abandon failed (details in the log)", true)
        end
    end
end

local restart = {}

-- Asks for a restart (the hotkeys and menus); while holding, it answers Yes.
function restart.request() restart_requested = true end
function restart.is_holding() return phase == "holding" end
restart.update = update_restart
restart.update_mute = update_mute
restart.finish_leftover_hold = finish_leftover_hold

return restart
