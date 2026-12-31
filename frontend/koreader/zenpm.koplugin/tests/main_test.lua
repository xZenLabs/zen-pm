local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. package.path

local stopped = 0
local uninstalled = 0
local quit = 0
local scheduled
local reopened
local actions = {}
local update_events = {}
local close_ok = true
local network_connected = true
local network_retry_callback
local setup_calls, setup_fault, setup_logs = 0, nil, {}

package.preload["i18n"] = function()
    return {
        install = function()
            package.loaded["gettext"] = function(value) return value end
        end,
        uninstall = function() uninstalled = uninstalled + 1 end,
    }
end
package.preload["dispatcher"] = function()
    return {
        registerAction = function(_i, name, action)
            actions[name] = action
        end,
    }
end
package.preload["ui/uimanager"] = function()
    return {
        nextTick = function(_i, callback) scheduled = callback end,
        quit = function(_i, exit_code) return exit_code or 0 end,
    }
end
package.preload["ui/network/manager"] = function()
    return {
        willRerunWhenConnected = function(_i, callback)
            if network_connected then return false end
            network_retry_callback = callback
            return true
        end,
    }
end
package.preload["ui/widget/container/widgetcontainer"] = function()
    return { extend = function(_i, prototype) return prototype end }
end
package.preload["ui/widget/iconwidget"] = function() return { init = function() end } end
package.preload["gettext"] = function()
    return function() error("gettext captured before translations were installed") end
end
package.preload["json"] = function() return {} end
package.preload["socket.http"] = function() return {} end
package.preload["ltn12"] = function() return {} end
package.preload["socket"] = function() return { gettime = function() return 0 end } end
package.preload["launcher"] = function()
    return {
        open = function() return true end,
        open_after_restart = function(plugin) reopened = plugin end,
        quit = function() quit = quit + 1 end,
        get_app = function()
            return {
                close_book_before_update = function()
                    table.insert(update_events, "close")
                    return close_ok, "backend unavailable"
                end,
                daemon = { log_cli = function() end },
            }
        end,
    }
end
-- KOReader shares package.loaded across plugins. A generic module cached by
-- another plugin must not replace ZenPM's constants.
package.loaded["constants"] = {}
package.loaded["zenpm_constants"] = nil
local Constants = require("zenpm_constants")
assert(Constants.PLUGIN_DIR == root)
package.preload["daemon"] = function()
    return {
        new = function()
            return {
                stop_standalone_backend = function() stopped = stopped + 1 end,
                log_cli = function(_i, message) table.insert(setup_logs, message) end,
                ensure_backend_files = function()
                    setup_calls = setup_calls + 1
                    if setup_fault == "crash" then error("disk gone") end
                    return false, setup_fault
                end,
                ensure = function()
                    table.insert(update_events, "ensure")
                    return true
                end,
            }
        end,
    }
end

local original_dofile = dofile
dofile = function(path)
    if path == root .. "/i18n.lua" then return require("i18n") end
    if path == root .. "/client.lua" then
        return { new = function()
            return { update_all_packages = function()
                table.insert(update_events, "update")
                return true
            end }
        end }
    end
    return original_dofile(path)
end
local ZenPM = dofile(root .. "/main.lua")
dofile = original_dofile
ZenPM.ui = { menu = { registerToMainMenu = function() end } }
-- Backend setup is retried by each instance until it succeeds, then left alone.
setup_fault = "crash"
ZenPM:init()
setup_fault = "no backend"
ZenPM:init()
assert(setup_calls == 2)
assert(setup_logs[1]:find("CLI setup crashed: ", 1, true) and setup_logs[1]:find("disk gone", 1, true))
assert(setup_logs[2] == "CLI setup failed: no backend")
setup_fault = nil
ZenPM:init()
assert(setup_calls == 3 and #setup_logs == 2) -- nothing is logged on a routine start
setup_fault = "crash"
ZenPM:init()
assert(setup_calls == 3 and #setup_logs == 2)
assert(actions.zenpm.title == "ZenPM: Open")
assert(actions.zenpm_update_all.title == "ZenPM: Update All")
assert(scheduled)
scheduled()
assert(reopened == ZenPM)
-- KOReader sends CloseWidget on every book open, so it must not stop the
-- backend; only a real KOReader exit does.
ZenPM:onCloseWidget()
assert(stopped == 0)
assert(uninstalled == 0)
assert(quit == 1)

local UIManager = require("ui/uimanager")
ZenPM:init() -- A second plugin instance must not hook quit twice.
UIManager:quit(false)
assert(stopped == 0)
assert(UIManager:quit(86) == 86)
assert(stopped == 1)
assert(UIManager:quit() == 0)
assert(stopped == 1)

network_connected = false
assert(ZenPM:onUpdateAllZenPMPlugins())
assert(#update_events == 0 and type(network_retry_callback) == "function")
network_connected = true
network_retry_callback()
assert(table.concat(update_events, ",") == "close,ensure,update")
update_events = {}
close_ok = false
assert(not ZenPM:onUpdateAllZenPMPlugins())
assert(table.concat(update_events, ",") == "close")

do
    local custom_icon
    package.loaded["ui/images"] = {
        custom_icon = function(name)
            assert(name == "notice-question")
            return custom_icon
        end,
        asset = function(name) return Constants.ASSET_DIR .. "/" .. name end,
    }
    local icon = { icon = "notice-question" }
    require("ui/widget/iconwidget").init(icon)
    assert(icon.file == Constants.ASSET_DIR .. "/zen.svg")
    custom_icon = "/custom/notice-question.png"
    require("ui/widget/iconwidget").init(icon)
    assert(icon.file == custom_icon)
end

print("main tests passed")
