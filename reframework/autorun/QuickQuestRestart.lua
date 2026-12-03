-- Quick Quest Restart (REFramework, Monster Hunter Rise)
-- F5 / Select + R3 restarts a solo quest as if freshly departed. Settings: REFramework menu, or the
-- game's options menu with the Custom In-Game Mod Menu API.
--   QuickQuestRestart/restart.lua   the restart (phases, hooks, reload, cleanup, hold box)
--   QuickQuestRestart/controls.lua  settings, restart key and controller combo
--   QuickQuestRestart/menus.lua     the menu pages
local util = require("QuickQuestRestart.util")
local restart = require("QuickQuestRestart.restart")
local controls = require("QuickQuestRestart.controls")
require("QuickQuestRestart.menus")

---- Main update (game thread) -------------------------------------------------
-- The game's managers appear together about 10 s after launch.
local ready = false
re.on_pre_application_entry("UpdateBehavior", function()
    if not ready then
        if not util.singleton("snow.QuestManager") or not util.singleton("snow.SnowGameManager") then return end
        ready = true
        util.try("finish leftover hold", restart.finish_leftover_hold)
    end
    if controls.poll(restart.is_holding()) then restart.request() end
    restart.update(controls.settings.hold)
end)

util.log_info("Loaded v" .. util.VERSION)
