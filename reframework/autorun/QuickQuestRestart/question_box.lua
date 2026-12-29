-- Quick Quest Restart: the "Restart the quest?" question, the game's own Yes/No box over its own pause (the Start
-- menu's Pause Game, without the "Paused." window).
-- It keeps no state: restart.lua's phases say when to pause, ask and close.
local util = require("QuickQuestRestart.util")
local try, singleton, type_def, enum = util.try, util.singleton, util.type_def, util.enum

local question_box = {}

---- Pause ---------------------------------------------------------------------
local SYSTEM_PAUSE = enum("snow.RistrictType", { "SystemPause" }).SystemPause
local PAUSE_MANAGER = "snow.UpdateAndDrawRistrictManager"
-- Both are applied later in the frame.
function question_box.request_pause() type_def(PAUSE_MANAGER):get_method("requestRistrict"):call(nil, SYSTEM_PAUSE) end
local function request_unpause() type_def(PAUSE_MANAGER):get_method("requestBreakRistrict"):call(nil, SYSTEM_PAUSE) end
function question_box.is_paused() return singleton(PAUSE_MANAGER):call("isRistricted", SYSTEM_PAUSE) end

-- The player's own pause: it always has its window.
function question_box.is_pause_window_open() return singleton("snow.gui.GuiManager"):call("isOpenPauseWindow") end

function question_box.unpause()   -- leaves the player's own pause alone
    try("unpause", function()
        if question_box.is_paused() and not question_box.is_pause_window_open() then request_unpause() end
    end)
end

---- Box -----------------------------------------------------------------------
-- The box doesn't hold its text: it needs a string that is never freed (a Lua string crashed).
local QUESTION_KEPT = sdk.create_managed_string("Restart the quest?"):add_ref_permanent()
local BOX_LAYER = 58   -- SaveCheck, above the game's pause (56)
local OPEN_YN_SIGNATURE = "setOpenYNInfo(System.String, snow.gui.GuiManager.YNInfoUIState, "
    .. "snow.gui.SnowGuiCommonUtility.Segment, System.Boolean, System.Boolean, snow.quest.QuestData, System.Guid, System.Single)"
local YN_STATE   = enum("snow.gui.GuiManager.YNInfoUIState", { "SELECT_YES", "SELECT_NO" })
local YN_RESULT  = enum("snow.gui.GuiManager.YNInfoResult", { "Yes", "No", "None" })

-- Also true for a question of the game's own: it is the same box.
function question_box.is_box_open() return singleton("snow.gui.GuiManager"):call("isOpenYNInfo") end

function question_box.open()
    local no_guid = ValueType.new(type_def("System.Guid"))   -- no title
    singleton("snow.gui.GuiManager"):call(OPEN_YN_SIGNATURE, QUESTION_KEPT, YN_STATE.SELECT_YES, BOX_LAYER,
        false, false, nil, no_guid, 0.0)
end

-- The calls the box makes for its buttons, but reading the system input too (enableSys), which is never blocked.
local BUTTON_READS = type_def("snow.gui.StmGuiInput")
local CURSOR = enum("snow.StmInputManager.UI_INPUT", { "CONF_MENU_CURSOR_LEFT", "CONF_MENU_CURSOR_RIGHT" })
local function cursor_pressed(direction)
    return BUTTON_READS:get_method("andTrg"):call(nil, direction, 0, 0, 0, 0, 0, 0, 0, 0, 0, true, false)
end
local function result_from_system_input(gui_manager)
    if cursor_pressed(CURSOR.CONF_MENU_CURSOR_LEFT) then gui_manager:call("setYNInfoState", YN_STATE.SELECT_YES) end
    if cursor_pressed(CURSOR.CONF_MENU_CURSOR_RIGHT) then gui_manager:call("setYNInfoState", YN_STATE.SELECT_NO) end
    if BUTTON_READS:get_method("getCancelButtonTrg"):call(nil, 0, true) then return YN_RESULT.No end
    if BUTTON_READS:get_method("getDecideButtonTrg"):call(nil, 0, true) then
        return gui_manager:call("getYNInfoSelectState") == YN_STATE.SELECT_YES and YN_RESULT.Yes or YN_RESULT.No
    end
    return YN_RESULT.None
end

-- Once per update while the box is up: "yes", "no" (also when something closed the box), or nil while waiting.
function question_box.poll()
    if not question_box.is_box_open() then return "no" end
    local gui_manager = singleton("snow.gui.GuiManager")
    -- The pause stops the scene folder the box is in, which left it a still image. Lifting the pause turns the
    -- folder back on anyway.
    gui_manager:call("get_refGuiCommonYNInfoWindow"):call("get_GameObject"):call("get_Folder"):call("set_UpdateSelf", true)
    local result = gui_manager:call("updateYNInfoWindow", 0)
    -- The game blocks the box's input during a fade-out (a faint) and while a quest is failing.
    if result == YN_RESULT.None and not singleton("snow.Pad"):call("isInputEnable") then
        result = result_from_system_input(gui_manager)
    end
    if result == YN_RESULT.Yes then return "yes" end
    if result == YN_RESULT.No then return "no" end
    return nil
end

local function close_box()
    if question_box.is_box_open() then singleton("snow.gui.GuiManager"):call("closeYNInfo") end
end

-- Closes the question and lets the game continue.
function question_box.close()
    try("close the box", close_box)
    question_box.unpause()
end

-- Reset Scripts while asking leaves the game paused, with or without the box (a faint closes it): the next load
-- answers No.
function question_box.clear_leftover()
    if not question_box.is_paused() or question_box.is_pause_window_open() then return end
    question_box.close()
    util.log_info("Lifted the pause left by a question at Reset Scripts")
end

return question_box
