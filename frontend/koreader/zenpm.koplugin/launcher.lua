local Settings = require("zenpm_settings")

local Launcher = {
    app = nil,
}

-- KOReader keeps one global Lua module cache for all plugins. Register our
-- app under a ZenPM-specific name so another plugin's app.lua cannot replace it.
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local plugin_dir = assert(source:match("^(.*)/[^/]+$"))
if not package.preload["zenpm_app"] then
    package.preload["zenpm_app"] = function()
        return dofile(plugin_dir .. "/app.lua")
    end
end

local function app_module()
    return require("zenpm_app")
end

function Launcher.get_app(plugin)
    if not Launcher.app then
        local App = app_module()
        Launcher.app = App:new(plugin)
        Launcher.app.quit = function(app)
            local function release()
                if Launcher.app == app then Launcher.app = nil end
            end
            if app:close() then
                app.release_when_idle = release
            else
                release()
            end
        end
    elseif plugin then
        Launcher.app.plugin = plugin
    end
    return Launcher.app
end

function Launcher.open(plugin)
    Launcher.get_app(plugin):show()
    return true
end

-- Checks the flag without loading the app, which is slow to load.
function Launcher.open_after_restart(plugin)
    if not Settings.consume_reopen_after_restart() then return false end
    return Launcher.open(plugin)
end

function Launcher.quit()
    local app = Launcher.app
    -- An app closing its book for an update outlives that ReaderUI; see
    -- App:close_book_before_update.
    if app and not app.moving_to_file_manager then
        app:quit()
    end
    return true
end

return Launcher
