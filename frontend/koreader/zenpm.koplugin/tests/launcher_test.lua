local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. package.path

local shown = 0
local closed = 0
local reopen_after_restart = false
package.preload["app"] = function()
    return {
        new = function()
            return {}
        end,
    }
end
package.preload["zenpm_settings"] = function()
    return { consume_reopen_after_restart = function() return reopen_after_restart end }
end
package.preload["zenpm_app"] = function()
    return {
        new = function()
            return {
                show = function() shown = shown + 1 end,
                close = function() closed = closed + 1 end,
            }
        end,
    }
end

local Launcher = require("launcher")
assert(Launcher.open({}))
assert(shown == 1)
assert(not Launcher.open_after_restart({}))
reopen_after_restart = true
assert(Launcher.open_after_restart({}))
assert(shown == 2)

-- Closing a book for an update closes ReaderUI's ZenPM instance, but the app
-- moves to the file manager and must keep its view.
local app = Launcher.app
app.moving_to_file_manager = true
assert(Launcher.quit())
assert(closed == 0 and Launcher.app == app)
app.moving_to_file_manager = nil
assert(Launcher.quit())
assert(closed == 1 and Launcher.app == nil)

local owner = Launcher.get_app({})
owner.close = function() return true end
owner:quit()
assert(Launcher.get_app({}) == owner)
assert(Launcher.quit() and Launcher.app == owner)
owner.release_when_idle()
assert(Launcher.app == nil)
