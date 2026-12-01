-- Quick Quest Restart: the settings, the restart key and controller combo, and their labels.
local util = require("QuickQuestRestart.util")
local try, singleton, type_def, enum, skip_while = util.try, util.singleton, util.type_def, util.enum, util.skip_while

---- Buttons and keys ----------------------------------------------------------
-- The real pad buttons (other snow.Pad.Button bits are virtual), in display order.
--   pad:    snow.Pad.Button name (the game calls the bumpers LT/RT and the triggers LB/RB)
--   glyph:  icon name in the game's font
--   labels: per button icon option: Xbox 360, Xbox One, PS4, PS5, Nintendo (one = same for all)
local BUTTONS = {
    { pad = "LU", glyph = "LU", labels = { "D-Up" } },
    { pad = "LD", glyph = "LD", labels = { "D-Down" } },
    { pad = "LL", glyph = "LL", labels = { "D-Left" } },
    { pad = "LR", glyph = "LR", labels = { "D-Right" } },
    { pad = "RU", glyph = "RU", labels = { "Y", "Y", "Triangle", "Triangle", "X" } },
    { pad = "RD", glyph = "RD", labels = { "A", "A", "Cross", "Cross", "B" } },
    { pad = "RL", glyph = "RL", labels = { "X", "X", "Square", "Square", "Y" } },
    { pad = "RR", glyph = "RR", labels = { "B", "B", "Circle", "Circle", "A" } },
    { pad = "LT", glyph = "L1", labels = { "LB", "LB", "L1", "L1", "L" } },
    { pad = "LB", glyph = "L2", labels = { "LT", "LT", "L2", "L2", "ZL" } },
    { pad = "RT", glyph = "R1", labels = { "RB", "RB", "R1", "R1", "R" } },
    { pad = "RB", glyph = "R2", labels = { "RT", "RT", "R2", "R2", "ZR" } },
    { pad = "LS", glyph = "LS", labels = { "LS", "LS", "L3", "L3", "L-Stick" } },
    { pad = "RS", glyph = "RS", labels = { "RS", "RS", "R3", "R3", "R-Stick" } },
    { pad = "CL", glyph = "CL", labels = { "Back", "View", "Share", "Create", "-" } },
    { pad = "CR", glyph = "CR", labels = { "Start", "Menu", "Options", "Options", "+" } },
}
local PAD, REAL_PAD_BUTTONS = {}, 0   -- PAD: snow.Pad.Button name -> bit
for _, button in ipairs(BUTTONS) do
    button.bit = type_def("snow.Pad.Button"):get_field(button.pad):get_data(nil)
    PAD[button.pad] = button.bit
    REAL_PAD_BUTTONS = REAL_PAD_BUTTONS | button.bit
end

-- Key names, and glyph names in the game's font (from snow.StmInputConfig.kbd_icon_assign).
local KEYS = {
    [0x08] = { "Backspace", "BS" }, [0x09] = { "Tab", "TAB" }, [0x0D] = { "Enter", "ENTER" },
    [0x10] = { "Shift", "SHIFT" }, [0x11] = { "Ctrl", "CTRL" }, [0x12] = { "Alt", "ALT" },
    [0x13] = { "Pause" }, [0x14] = { "Caps Lock", "CAPS" }, [0x20] = { "Space", "SPACE" },
    [0x21] = { "Page Up", "PU" }, [0x22] = { "Page Down", "PD" }, [0x23] = { "End", "END" },
    [0x24] = { "Home", "HOME" }, [0x25] = { "Left", "CUR_L" }, [0x26] = { "Up", "CUR_U" },
    [0x27] = { "Right", "CUR_R" }, [0x28] = { "Down", "CUR_D" }, [0x2C] = { "Print Screen" },
    [0x2D] = { "Insert", "INS" }, [0x2E] = { "Delete", "DEL" }, [0x5B] = { "Win" }, [0x5C] = { "Win" },
    [0x6A] = { "Num *", "CODE_02" }, [0x6B] = { "Num +", "CODE_04" }, [0x6D] = { "Num -", "CODE_03" },
    [0x6E] = { "Num .", "CODE_05" }, [0x6F] = { "Num /", "CODE_01" }, [0x91] = { "Scroll Lock" },
    [0xBA] = { ";", "CODE_12" }, [0xBB] = { "=", "CODE_11" }, [0xBC] = { ",", "CODE_13" },
    [0xBD] = { "-", "CODE_03" }, [0xBE] = { ".", "CODE_05" }, [0xBF] = { "/", "CODE_07" },
    [0xC0] = { "`", "CODE_08" }, [0xDB] = { "[", "CODE_09" }, [0xDC] = { "\\", "CODE_07" },
    [0xDD] = { "]", "CODE_10" }, [0xDE] = { "'", "CODE_06" }, [0xE2] = { nil, "CODE_14" },
}

-- A key's name, or its glyph if `glyph` and the game has one.
local function key_label(code, glyph)
    local name, icon = table.unpack(KEYS[code] or {})
    if code >= 0x60 and code <= 0x69 then                      -- numpad digits
        name, icon = "Num " .. (code - 0x60), "NUM_" .. (code - 0x60)
    elseif code >= 0x70 and code <= 0x87 then                  -- F1-F24 (glyphs up to F12)
        name = "F" .. (code - 0x6F)
        icon = code <= 0x7B and name or nil
    elseif (code >= 0x30 and code <= 0x39) or (code >= 0x41 and code <= 0x5A) then   -- 0-9, A-Z
        name, icon = string.char(code), string.char(code)
    end
    if glyph and icon then return "<ICON KBD_" .. icon .. ">" end
    return name or string.format("Key 0x%X", code)
end

-- Pad style 1-5 follows Options -> button icon type. Pad glyphs (GPD_<style>_<glyph>) stay pad
-- glyphs in keyboard mode, unlike the game's PAD_* tags.
local ICON_OPTION = enum("snow.StmInputManager.DisplayButtonIcon", { "Pad1", "Pad5" })
local icon_type_method = type_def("snow.StmInputConfig"):get_method("getOptionGamePadIconType")
local pad_style = 1
local function update_pad_style()   -- only when a menu shows the bindings
    local option = icon_type_method:call(singleton("snow.StmInputConfig"))
    if option >= ICON_OPTION.Pad1 and option <= ICON_OPTION.Pad5 then
        pad_style = option - ICON_OPTION.Pad1 + 1
    end
end

-- A combo's button labels, or glyphs if `glyph`.
local function combo_label(buttons, glyph)
    if buttons == 0 then return "None" end
    local labels = {}
    for _, button in ipairs(BUTTONS) do
        if buttons & button.bit ~= 0 then
            labels[#labels + 1] = glyph and string.format("<ICON GPD_%d_%s>", pad_style, button.glyph)
                or button.labels[pad_style] or button.labels[1]
        end
    end
    return table.concat(labels, " + ")
end

---- Settings and input --------------------------------------------------------
local VK_ESCAPE, VK_F5 = 0x1B, 0x74   -- Windows virtual-key codes
local SETTINGS_FILE = "QuickQuestRestart.json"
local settings = { enabled = true, key = VK_F5, pad_combo = PAD.CL | PAD.RS, hold = false }   -- pad_combo 0 = none
for name, value in pairs(json.load_file(SETTINGS_FILE) or {}) do
    if settings[name] ~= nil then settings[name] = value end
end
local function save_settings() json.dump_file(SETTINGS_FILE, settings) end

local combo_was_down = false
local waiting_for_key = false                        -- rebinding the key
local recording_combo, recorded_buttons = false, 0   -- rebinding the combo
-- After a capture starts or ends, input waits until everything is released, so the press that
-- started it isn't captured and the one that ended it doesn't act elsewhere.
local release_wait = false
local function start_key_capture() waiting_for_key, release_wait = true, true end
local function start_combo_capture() recording_combo, recorded_buttons, release_wait = true, 0, true end
local function end_capture() waiting_for_key, recording_combo, release_wait = false, false, true end

-- The two bindings as a menu shows them. live: show the combo as it is held. The game's options
-- menu rebuilds its page on every text change (its API frees the old page then), so it only gets
-- the result.
local function binding_texts(glyph, live)
    try("pad style", update_pad_style)
    local key_text = waiting_for_key and "Press a key..." or key_label(settings.key, glyph)
    if recording_combo and (recorded_buttons == 0 or not live) then return key_text, "Hold buttons..." end
    return key_text, combo_label(recording_combo and recorded_buttons or settings.pad_combo, glyph)
end

-- While capturing, the game's options window ignores input (Esc would also go back).
skip_while("snow.gui.GuiOptionWindow", "updateOptionOperation()", function()
    return waiting_for_key or recording_combo or release_wait
end)

-- The engine's keyboard (Windows key codes, game window only). Not snow.GameKeyboard: the game
-- stops feeding it during the quest-failed stamp.
local keyboard_device_method = type_def("via.hid.Keyboard"):get_method("get_Device")
local key_pressed_method = type_def("via.hid.KeyboardDevice"):get_method("isTrigger")   -- this frame
local key_held_method    = type_def("via.hid.KeyboardDevice"):get_method("isDown")
local raw_pad_field      = type_def("snow.Pad"):get_field("hard")
local held_buttons_field = type_def("snow.Pad.Device"):get_field("_on")

local function held_pad_buttons()
    local raw_pad = raw_pad_field:get_data(singleton("snow.Pad"))
    return held_buttons_field:get_data(raw_pad) & REAL_PAD_BUTTONS
end

local function first_key(keyboard, method)   -- from 0x08: skips mouse buttons
    for code = 0x08, 0xFE do
        if method:call(keyboard, code) then return code end
    end
end

-- Returns true when the restart key or combo was pressed. holding: they also answer the hold's box
-- while the hotkeys are off.
local function poll_input(holding)
    local pressed = false
    local keyboard = keyboard_device_method:call(nil)
    local held_buttons = held_pad_buttons()

    if release_wait then
        release_wait = held_buttons ~= 0 or first_key(keyboard, key_held_method) ~= nil
    elseif waiting_for_key then
        local code = first_key(keyboard, key_pressed_method)
        if code then
            if code ~= VK_ESCAPE then
                settings.key = code
                save_settings()
            end
            end_capture()
        end
    elseif recording_combo then
        recorded_buttons = recorded_buttons | held_buttons   -- saved when all are released
        if key_pressed_method:call(keyboard, VK_ESCAPE) then
            end_capture()
        elseif held_buttons == 0 and recorded_buttons ~= 0 then
            settings.pad_combo = recorded_buttons
            save_settings()
            end_capture()
        end
    elseif settings.enabled or holding then
        if key_pressed_method:call(keyboard, settings.key) then pressed = true end
        local combo = settings.pad_combo
        local combo_down = combo ~= 0 and (held_buttons & combo) == combo
        if combo_down and not combo_was_down then pressed = true end
        combo_was_down = combo_down
    end
    return pressed
end

local controls = {}

controls.settings = settings
controls.save_settings = save_settings
controls.binding_texts = binding_texts
controls.start_key_capture = start_key_capture
controls.start_combo_capture = start_combo_capture
controls.poll = poll_input
function controls.is_waiting_for_key() return waiting_for_key end
function controls.is_recording_combo() return recording_combo end

return controls
