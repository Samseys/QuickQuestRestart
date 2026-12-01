-- Quick Quest Restart: its pages in the REFramework menu and the game's options menu.
local util = require("QuickQuestRestart.util")
local controls = require("QuickQuestRestart.controls")
local restart = require("QuickQuestRestart.restart")
local settings, save_settings, binding_texts = controls.settings, controls.save_settings, controls.binding_texts
local start_key_capture, start_combo_capture = controls.start_key_capture, controls.start_combo_capture

---- REFramework menu ----------------------------------------------------------
local function tooltip(text) if imgui.is_item_hovered() then imgui.set_tooltip(text) end end
local function checkbox(label, name)
    local changed
    changed, settings[name] = imgui.checkbox(label, settings[name])
    if changed then save_settings() end
end

re.on_draw_ui(function()
    if not imgui.tree_node("Quick Quest Restart") then return end
    checkbox("Hotkeys enabled", "enabled")
    checkbox("Hold before restart", "hold")
    tooltip("The reloaded quest waits on a black screen until you answer the game's box:\nYes starts it, No returns to the village. The restart key or combo also answers Yes.")

    local key_text, combo_text = binding_texts(false, true)
    imgui.text("Restart key:")
    imgui.same_line()
    if imgui.button(key_text) and not controls.is_waiting_for_key() then start_key_capture() end
    if not controls.is_waiting_for_key() then tooltip("Click, then press the key you want to use.") end

    imgui.text("Controller:")
    imgui.same_line()
    if imgui.button(combo_text) and not controls.is_recording_combo() then start_combo_capture() end
    if not controls.is_recording_combo() then
        tooltip("Click, hold the buttons together, then release them.")
        if settings.pad_combo ~= 0 then
            imgui.same_line()
            if imgui.button("Clear") then
                settings.pad_combo = 0
                save_settings()
            end
        end
    end
    -- Always one line, so the menu doesn't shift while rebinding.
    imgui.text(controls.is_waiting_for_key() and "Esc cancels."
        or controls.is_recording_combo() and "Hold the buttons together, release to save. Esc cancels." or "")

    if imgui.button("Restart quest now") then restart.request() end
    tooltip("Same as pressing the restart key. Only works in an active quest.")
    local status = util.status
    if status.text ~= "" and os.clock() - status.shown_at < 10 then imgui.text(status.text) end
    imgui.tree_pop()
end)

---- Game options menu (Custom In-Game Mod Menu API, if installed) -------------
local has_mod_menu, mod_menu = pcall(require, "ModOptionsMenu.ModMenuApi")
if has_mod_menu and mod_menu then
    -- Defined once: the API rebuilds the menu whenever it gets a different table.
    local OFF_ON = { "Off", "On" }
    local TOGGLES = {
        { "Hotkeys", "enabled", "Enables or disables the restart key and controller combo.",
            { "The restart key and controller combo do nothing.", "The restart key and controller combo restart the quest." } },
        { "Hold before restart", "hold", "Asks before the restarted quest starts: Yes starts it, No returns to the village.",
            { "The quest restarts right away.", "The reloaded quest waits until you answer: Yes starts it, No returns to the village." } },
    }
    mod_menu.OnMenu("Quick Quest Restart", "Restart the current solo quest with a hotkey.", function()
        mod_menu.Label("Created by: <COL RED>Samsey</COL>", "")
        mod_menu.Label("Version: <COL RED>" .. util.VERSION .. "</COL>", "")

        mod_menu.Header("Controls")
        for _, toggle in ipairs(TOGGLES) do
            local label, name, description, messages = table.unpack(toggle)
            local changed
            changed, settings[name] = mod_menu.Toggle(label, settings[name], description, OFF_ON, messages)
            if changed then save_settings() end
        end
        local key_text, combo_text = binding_texts(true)
        if mod_menu.Button("Restart key", key_text, false, "Select, then press the key you want to use.\nEsc cancels.") then
            start_key_capture()
        end
        if mod_menu.Button("Controller", combo_text, false, "Select, hold the buttons together, then release them.\nEsc cancels.") then
            start_combo_capture()
        end

        mod_menu.Header("Quest")
        if mod_menu.Button("Restart quest now", "Restart", false, "Only works in an active solo quest.") then
            restart.request()
        end
    end)
end
