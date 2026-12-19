-- ZenPM's settings file, apart from the app: start-up checks one flag and must not load the app.
local Daemon = require("daemon")

local Settings = {}
local config_settings = nil

local function open_config()
    if config_settings then return config_settings end
    local ok_ls, LuaSettings = pcall(require, "luasettings")
    if not (ok_ls and LuaSettings) then return nil end
    local ok_home, home = pcall(function() return Daemon:state_home() end)
    if not (ok_home and type(home) == "string" and home ~= "") then return nil end
    local ok_open, settings = pcall(function()
        return LuaSettings:open(home .. "/config.lua")
    end)
    if not ok_open or not settings then return nil end
    config_settings = settings
    return config_settings
end

function Settings.load(key, default)
    local settings = open_config()
    if not settings then return default end
    local value = settings:readSetting(key)
    if value == nil then return default end
    return value
end

function Settings.save(key, value)
    local settings = open_config()
    if not settings then return end
    settings:saveSetting(key, value)
    settings:flush()
end

-- True once after a restart that asked to reopen ZenPM.
function Settings.consume_reopen_after_restart()
    if not Settings.load("reopen_after_restart", false) then return false end
    Settings.save("reopen_after_restart", false)
    return true
end

return Settings
