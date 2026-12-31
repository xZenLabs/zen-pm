local Dispatcher = require("dispatcher")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local Launcher = require("launcher")
local Constants = require("zenpm_constants")
local I18n = dofile(Constants.PLUGIN_DIR .. "/i18n.lua")
-- Translations are shared by reader and file-manager instances.
I18n.install()
local _ = require("gettext")
local Daemon = require("daemon")
local Client = dofile(Constants.PLUGIN_DIR .. "/client.lua")

local function use_zen_confirmation_icon()
    local IconWidget = require("ui/widget/iconwidget")
    if IconWidget.__zenpm_confirmation_icon_patched then return end
    IconWidget.__zenpm_confirmation_icon_patched = true

    local init = IconWidget.init
    function IconWidget:init()
        init(self)
        if self.icon == "notice-question" then
            local Images = require("ui/images")
            self.file = Images.custom_icon("notice-question") or Images.asset("zen.svg")
        end
    end
end

-- USB mass storage unmounts Kobo's onboard filesystem immediately after
-- KOReader exits. Stop the backend first so it cannot keep that storage busy
-- and block the handoff.
--
-- CloseWidget is not an exit signal: KOReader closes ReaderUI/FileManager on
-- every book open. Every real exit (quit, restart, USB mass storage, power
-- off) goes through UIManager:quit, so hook that instead.
local function stop_backend_on_koreader_exit()
    local quit = UIManager.quit
    if UIManager.__zenpm_quit_patched or type(quit) ~= "function" then return end
    UIManager.__zenpm_quit_patched = true

    local stopped = false
    function UIManager:quit(exit_code, ...)
        -- KOReader can call quit() again once the window stack is empty, and
        -- quit(false) is rejected without exiting.
        if exit_code ~= false and not stopped then
            stopped = true
            pcall(function()
                Daemon:new():stop_standalone_backend()
            end)
        end
        return quit(self, exit_code, ...)
    end
end

-- The backend files belong to the process, not to each reader or file manager:
-- set up once, try again after a failure. Opening ZenPM repairs them anyway.
local backend_files_ready = false

local ZenPM = WidgetContainer:extend{
    name = "zenpm",
    is_doc_only = false,
}

function ZenPM:onDispatcherRegisterActions()
    Dispatcher:registerAction("zenpm", {
        category = "none",
        event = "OpenZenPM",
        title = _("ZenPM: Open"),
        general = true,
    })
    Dispatcher:registerAction("zenpm_update_all", {
        category = "none",
        event = "UpdateAllZenPMPlugins",
        title = _("ZenPM: Update All"),
        general = true,
    })
end

function ZenPM:init()
    I18n.install()
    use_zen_confirmation_icon()
    stop_backend_on_koreader_exit()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    -- A background queue outlives the reader or file manager that started it.
    if Launcher.app and Launcher.app.release_when_idle then
        Launcher.get_app(self):intercept_koreader_exit()
    end
    if not backend_files_ready then
        local daemon = Daemon:new()
        local ok, result, err = pcall(daemon.ensure_backend_files, daemon)
        if not ok then
            daemon:log_cli("CLI setup crashed: " .. tostring(result))
        elseif err then
            daemon:log_cli("CLI setup failed: " .. tostring(err))
        else
            backend_files_ready = true
        end
    end
    UIManager:nextTick(function()
        Launcher.open_after_restart(self)
    end)
end

function ZenPM:onOpenZenPM()
    return Launcher.open(self)
end

function ZenPM:onUpdateAllZenPMPlugins()
    if NetworkMgr:willRerunWhenConnected(function()
        self:onUpdateAllZenPMPlugins()
    end) then return true end
    local app = Launcher.get_app(self)
    local closed, close_err = app:close_book_before_update()
    if not closed then
        app.daemon:log_cli("dispatcher update all failed to close book: " .. tostring(close_err))
        return false
    end
    local daemon = Daemon:new()
    local client = Client:new()
    local ready, err = daemon:ensure(client)
    if not ready then
        daemon:log_cli("dispatcher update all failed to start backend: " .. tostring(err))
        return false
    end
    local started, result = client:update_all_packages()
    if not started then
        daemon:log_cli("dispatcher update all failed: " .. tostring(result))
    end
    return started
end

function ZenPM:onZenPM()
    return Launcher.open(self)
end

function ZenPM:onZenpm()
    return Launcher.open(self)
end

function ZenPM:addToMainMenu(menu_items)
    menu_items.zenpm = {
        text = _("ZenPM"),
        callback = function()
            Launcher.open(self)
        end,
    }
end

function ZenPM.open(plugin)
    return Launcher.open(plugin)
end

function ZenPM:onCloseWidget()
    -- Runs on every book open, so keep it cheap: the backend is stopped on
    -- KOReader exit instead (see stop_backend_on_koreader_exit).
    Launcher.quit()
end

-- KOReader calls this only after the user selects “Remove settings” while
-- disabling or uninstalling the plugin.
function ZenPM:deletePluginSettings()
    local ok, removed = pcall(function()
        return Daemon:new():remove_all_settings()
    end)
    return ok and removed
end

return ZenPM
