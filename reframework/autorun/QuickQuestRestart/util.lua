-- Quick Quest Restart: helpers shared by its modules.
local util = {}

util.VERSION = "1.0.4"

function util.log_info(text) log.info("[QuickQuestRestart] " .. text) end

util.status = { text = "", shown_at = 0 }   -- shown in the REFramework menu for 10 s
function util.set_status(text)
    util.status.text, util.status.shown_at = text, os.clock()
    util.log_info(text)
end

-- pcall that logs failures, so a step broken by a game update shows in the log.
function util.try(label, fn, ...)
    local ok, result = pcall(fn, ...)
    if not ok then util.log_info(label .. " failed: " .. tostring(result)) end
    return ok, result
end

-- obj:call(method, ...) through try, also when obj is missing.
local function call(obj, method, ...) return obj:call(method, ...) end
function util.try_call(obj, method, ...) return util.try(method, call, obj, method, ...) end

util.singleton = sdk.get_managed_singleton
util.type_def = sdk.find_type_definition

-- Enum values read from the game.
function util.enum(type_name, names)
    local values = {}
    for _, name in ipairs(names) do
        values[name] = util.type_def(type_name):get_field(name):get_data(nil)
    end
    return values
end

-- A hook argument as an enum or UInt32 value.
function util.arg_u32(arg) return sdk.to_int64(arg) & 0xFFFFFFFF end

-- Pre-hook that skips the game's method while condition(args) is true.
function util.skip_while(type_name, signature, condition)
    sdk.hook(util.type_def(type_name):get_method(signature), function(args)
        if condition(args) then return sdk.PreHookResult.SKIP_ORIGINAL end
    end, nil)
end

return util
