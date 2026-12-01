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
-- The game's managers (these, the pad, ...) appear together about 10 s after launch, then live as
-- long as the game.
local quest_manager, game_manager = nil, nil
re.on_pre_application_entry("UpdateBehavior", function()
    if not quest_manager then
        quest_manager, game_manager = util.singleton("snow.QuestManager"), util.singleton("snow.SnowGameManager")
        if not quest_manager or not game_manager then
            quest_manager = nil
            return
        end
        util.try("finish leftover hold", restart.finish_leftover_hold, quest_manager)
    end
    if controls.poll(restart.is_holding()) then restart.request() end
    restart.update(quest_manager, game_manager, controls.settings.hold)
    util.try("mute", restart.update_mute)
end)

util.log_info("Loaded v" .. util.VERSION)
