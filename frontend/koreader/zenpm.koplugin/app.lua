local socket = require("socket")
local Device = require("device")
local Event = require("ui/event")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local ok_logger, logger = pcall(require, "logger")

local AppView = require("ui/app_view")
local BugReporter = require("bugreporter")
local Constants = require("zenpm_constants")
-- KOReader or another plugin may already have modules with these generic
-- names loaded. Load our implementations explicitly so cache entries cannot
-- replace them.
local Client = dofile(Constants.PLUGIN_DIR .. "/client.lua")
local Daemon = require("daemon")
local I18n = dofile(Constants.PLUGIN_DIR .. "/i18n.lua")
local Images = require("ui/images")
local Modals = require("ui/modals")
local Models = require("models")
local Theme = require("ui/theme")
local Updater = dofile(Constants.PLUGIN_DIR .. "/updater.lua")
local Util = require("zenpm_util")

local App = {}
-- Status probes run on KOReader's UI thread and retry on the next poll.
local PACKAGE_POLL_TIMEOUT = { block = 1, total = 1 }

local function new_readerbackdrop_state()
    return { enabled = false, page = 1, query = "", tag = "", loaded_tag = "", loading = false }
end

local function content_load_error_code(status_code, detail)
    local error_code = tonumber(status_code)
    for code in tostring(detail or ""):gmatch("HTTP%s+(%d%d%d)") do
        error_code = tonumber(code)
    end
    return error_code
end

local function log_content_load_error(content, package_id, detail, status_code)
    if not (ok_logger and logger and logger.warn) then return end
    local message = "ZenPM could not load " .. content .. " for " .. tostring(package_id)
    if status_code then
        message = message .. " (HTTP " .. tostring(status_code) .. ")"
    end
    logger.warn(message .. ": " .. tostring(detail or "request failed"))
end

local function log_update_failure(app, detail)
    local message = "ZenPM update failed: " .. tostring(detail or "unknown error")
    if ok_logger and logger and logger.warn then
        logger.warn(message)
    end
    local persisted = false
    if app.client and type(app.client.post_log) == "function" then
        local called, ok = pcall(app.client.post_log, app.client, message)
        persisted = called and ok == true
    end
    if not persisted and app.daemon and type(app.daemon.log_cli) == "function" then
        pcall(app.daemon.log_cli, app.daemon, message)
    end
end

-- UI preferences live in ZenPM's own config file (zenpm_settings).
local Settings = require("zenpm_settings")
App.load_setting = Settings.load
App.save_setting = Settings.save
App.consume_reopen_after_restart = Settings.consume_reopen_after_restart

local font_restart_pending = false

function App:defer_font_uninstall(pkg, asset)
    font_restart_pending = true
    local pending = App.load_setting("pending_font_uninstalls", {})
    if type(pending) ~= "table" then pending = {} end
    local id = pkg and pkg.id
    for _i, item in ipairs(pending) do
        if type(item) == "table" and item.id == id then
            self:restart_koreader()
            return
        end
    end
    table.insert(pending, { id = id, asset = asset })
    App.save_setting("pending_font_uninstalls", pending)
    self:restart_koreader()
end

function App:finish_deferred_font_uninstalls()
    if font_restart_pending or not self.backend_ready then return end
    local pending = App.load_setting("pending_font_uninstalls", {})
    if type(pending) ~= "table" or #pending == 0 then return end

    local remaining = {}
    for _i, item in ipairs(pending) do
        if type(item) ~= "table" or type(item.id) ~= "string" or item.id == "" then
            -- Discard malformed state rather than retrying it forever.
        else
            local ok = self.client:package_action(item.id, "uninstall", item.asset, nil)
            if not ok then table.insert(remaining, item) end
        end
    end
    App.save_setting("pending_font_uninstalls", remaining)
end

function App:new(plugin)
    local saved_sorts = App.load_setting("sorts", {})
    if type(saved_sorts) ~= "table" then saved_sorts = {} end
    if not App.load_setting("discover_sort_migrated", false) then
        saved_sorts.search = "published_at_desc"
        App.save_setting("sorts", saved_sorts)
        App.save_setting("discover_sort_migrated", true)
    end
    local o = {
        plugin = plugin,
        client = Client:new(),
        daemon = Daemon:new(),
        view = nil,
        busy = false,
        backend_ready = false,
        backend_starting = false,
        scan_plugins_on_open = false,
        image_files = {},
        readme_image_queue = {},
        readme_image_pending = {},
        readme_image_loading = false,
        package_image_queue = {},
        package_image_pending = {},
        package_image_loading = false,
        state = {
            page = "home",
            active_tab = "home",
            filter_installable = App.load_setting("filter_installable", true),
            advanced = App.load_setting("advanced_queue", false),
            direct_github = App.load_setting("direct_github", false),
            manual_version_picker = App.load_setting("manual_version_picker", App.load_setting("advanced", false)),
            show_all_builds = App.load_setting("show_all_builds", false),
            beta_updates = App.load_setting("beta_updates", false),
            alpha_updates = App.load_setting("alpha_updates", false),
            alpha_updates_unlocked = App.load_setting("alpha_updates_unlocked", false),
            update_version_taps = 0,
            show_kindle_scriptlets = App.load_setting("show_kindle_scriptlets", false),
            show_readme_images = App.load_setting("show_readme_images", true),
            base_font_size = Theme.normalize_base_font_size(App.load_setting("base_font_size", Theme.get_base_font_size())),
            filters = { search = "", categories = "", category = "", installed = "", source = "", readerbackdrop = "" },
            sorts = {
                search = saved_sorts.search or "published_at_desc",
                installed = saved_sorts.installed ~= "update_available" and saved_sorts.installed or "name_asc",
                installed_images = saved_sorts.installed_images or "installed_at_desc",
                sources = saved_sorts.sources or "name_asc",
                category = saved_sorts.category or "stars",
                source = saved_sorts.source or "stars",
                -- Tags come most used first or by name; older versions also saved Z-A.
                readerbackdrop = (saved_sorts.readerbackdrop == "name_asc" or saved_sorts.readerbackdrop == "name_desc")
                    and "name_asc" or "count",
                readerbackdrop_collections = (saved_sorts.readerbackdrop_collections == "follows"
                    or saved_sorts.readerbackdrop_collections == "newest")
                    and saved_sorts.readerbackdrop_collections or "likes",
            },
            scroll = {},
            packages = {},
            discover_packages = {},
            visible_packages = {},
            featured_packages = {},
            installed_packages = {},
            installed_folder = nil,
            categories = {},
            visible_categories = {},
            category_packages = {},
            repos = {},
            readerbackdrop = new_readerbackdrop_state(),
            readme_cache = {},
            release_notes_cache = {},
            current_package = nil,
            current_repo = nil,
            current_category = nil,
            details_from = "search",
            details_tab = "readme",
            details_featured_expanded = false,
            queue = {},
            queue_origin = nil,
            queue_running = false,
            loading = nil,
            error = nil,
            log_lines = {},
        },
    }
    setmetatable(o, self)
    self.__index = self
    Theme.set_base_font_size(o.state.base_font_size)
    return o
end

local function is_sdl_wayland_desktop()
    if os.getenv("WAYLAND_DISPLAY") == nil and os.getenv("SDL_VIDEODRIVER") ~= "wayland" then
        return false
    end
    if type(jit) == "table" and jit.os ~= "Linux" and jit.os ~= "BSD" and jit.os ~= "POSIX" then
        return false
    end

    local ok, Device = pcall(require, "device")
    if not ok or not Device then return false end
    local function device_bool(name)
        if type(Device[name]) ~= "function" then return false end
        local called, value = pcall(Device[name], Device)
        if called then return value == true end
        called, value = pcall(Device[name])
        return called and value == true
    end
    return device_bool("isSDL") or device_bool("isDesktop")
end

function App:run_update_task(task, trap_widget, on_done, force_in_process, timeout)
    local function finish(...)
        -- Trapper attaches this callback to let a tap cancel the subprocess.
        -- Once it returns, closing the progress modal must not resume the
        -- already-running coroutine again.
        if trap_widget then trap_widget.dismiss_callback = nil end
        on_done(...)
    end

    local function run_in_process()
        UIManager:nextTick(function()
            local invoked, called, ok, result = pcall(task)
            if invoked then
                finish(true, called, ok, result)
            else
                finish(true, false, called)
            end
        end)
    end

    -- Forking with live EGL state aborts KOReader on SDL/Wayland desktop.
    -- Android's JNI-backed runtime can likewise exit without returning the
    -- updater result to Trapper. Kobo self-updates can fail before entering
    -- the updater when forked, and the macOS emulator can return no result.
    -- Keep the local installation step in process on those platforms.
    if force_in_process
        or self.daemon:is_android()
        or self.daemon:detect_platform() == "kobo"
        or (self.daemon:detect_platform() == "host" and jit and jit.os == "OSX")
        or is_sdl_wayland_desktop() then
        run_in_process()
        return
    end

    local ok_trapper, Trapper = pcall(require, "ui/trapper")
    if not ok_trapper
        or type(Trapper) ~= "table"
        or type(Trapper.wrap) ~= "function"
        or type(Trapper.dismissableRunInSubprocess) ~= "function" then
        run_in_process()
        return
    end
    Trapper:wrap(function()
        local timed_out = false
        local function expire()
            if trap_widget and trap_widget.dismiss_callback then
                timed_out = true
                trap_widget.dismiss_callback()
            end
        end
        -- Socket timeouts do not cover libc DNS lookups. Only read-only checks
        -- supply a deadline: interrupting an installation could leave it partial.
        if timeout then UIManager:scheduleIn(timeout, expire) end
        local completed, called, ok, result = Trapper:dismissableRunInSubprocess(task, trap_widget)
        if timeout then UIManager:unschedule(expire) end
        if timed_out then
            finish(true, true, false, _("Could not connect to GitHub: update check timed out. Check your internet connection and try again."))
            return
        end
        finish(completed, called, ok, result)
    end)
end

local function package_title(pkg, fallback)
    return Models.package_display_name(pkg, fallback)
end

local function package_id(pkg)
    return Util.trim(tostring(pkg and (pkg.id or pkg.name) or "")):lower()
end

local function package_uses_source(pkg)
    return Util.trim(tostring(pkg and pkg.source_type or "")):lower() == "source"
end

local function package_has_github_source(pkg)
    return tostring(pkg and pkg.source or ""):match("^https://github%.com/[^/]+/[^/]+/?$") ~= nil
end

local function action_present(action)
    if action == "update" then
        return _("update")
    end
    if action == "downgrade" then
        return _("downgrade")
    end
    if action == "uninstall" then
        return _("uninstall")
    end
    if action == "reinstall" then
        return _("reinstall")
    end
    return _("install")
end

local function action_progress(action)
    if action == "update" then
        return _("Updating")
    end
    if action == "downgrade" then
        return _("Downgrading")
    end
    if action == "uninstall" then
        return _("Uninstalling")
    end
    if action == "reinstall" then
        return _("Reinstalling")
    end
    return _("Installing")
end

local function backend_action_for(action)
    if action == "reinstall" or action == "downgrade" then
        return "reinstall"
    end
    return action == "update" and "install" or action
end

local function action_done(action)
    if action == "update" then
        return _("updated")
    end
    if action == "install" then
        return _("installed")
    end
    if action == "reinstall" then
        return _("reinstalled")
    end
    if action == "downgrade" then
        return _("downgraded")
    end
    return _("uninstalled")
end

local function queue_key(id, asset)
    return tostring(id or "") .. "\0" .. tostring(asset or "")
end

local function package_is_koreader_plugin(pkg)
    if type(pkg) ~= "table" or type(pkg.platforms) ~= "table" then
        return false
    end
    if Models.is_patch_package(pkg) or Models.is_direct_asset_package(pkg) then
        return false
    end
    for _i, platform in ipairs(pkg.platforms) do
        if Util.trim(tostring(platform or "")):lower() == "koreader" then
            return true
        end
    end
    return false
end

local function package_supports_direct_github(pkg)
    return package_has_github_source(pkg)
        and (package_is_koreader_plugin(pkg) or Models.is_patch_package(pkg))
end

local function package_is_kindle_only(pkg)
    if type(pkg) ~= "table" or type(pkg.platforms) ~= "table" then
        return false
    end
    local kindle = false
    for _i, platform in ipairs(pkg.platforms) do
        platform = Util.trim(tostring(platform or "")):lower()
        if platform == "koreader" then
            return false
        end
        kindle = kindle or platform == "kindle" or platform == "kindleforge"
    end
    return kindle
end

local function queue_notice(pkg, action)
    local text = _("Added to Queue")
    if action ~= "uninstall" and package_is_kindle_only(pkg) then
        text = text .. "\n" .. _([[This will install as a "book" on the Kindle homescreen.]])
    end
    return text
end

local function is_zenpm_package(pkg)
    if type(pkg) ~= "table" then return false end
    local module = Util.trim(tostring(pkg.plugin_module or "")):lower()
    local id = Util.trim(tostring(pkg.id or "")):lower()
    return module == "zenpm" or id == "zenpm" or id == "zenpm-koreader"
end

local function action_installs_package(action)
    return action == "install" or action == "reinstall" or action == "update" or action == "downgrade"
end

-- The KOReader plugin name is its .koplugin directory basename.
local function koplugin_dir_basename(path)
    if type(path) ~= "string" then return nil end
    local base = path:gsub("[/\\]+$", ""):match("[^/\\]+$")
    if not base then return nil end
    return (base:gsub("%.koplugin$", ""))
end

local function koplugin_candidates(pkg)
    local candidates = {}
    local seen = {}
    local function add(value)
        if type(value) == "string" then
            value = Util.trim(value):gsub("%.koplugin$", "")
        end
        if type(value) == "string" and value ~= "" and not seen[value] then
            seen[value] = true
            table.insert(candidates, value)
        end
    end
    add(pkg and pkg.plugin_module)
    if pkg and type(pkg.plugin_module_aliases) == "table" then
        for _i, value in ipairs(pkg.plugin_module_aliases) do add(value) end
    end
    add(pkg and pkg.id)
    add(pkg and pkg.name)
    return candidates
end

-- Resolve the live KOReader plugin instance for a package by enumerating the
-- loaded plugins and matching on each instance's actual install directory
-- basename. This avoids guessing PluginLoader's internal key: we compare against
-- the directory KOReader really loaded the plugin from (instance.path). The
-- canonical module is preferred, then legacy aliases and the package id/name.
local function koreader_plugin_instance(pkg)
    if type(pkg) ~= "table" then return nil end
    local ok, PluginLoader = pcall(require, "pluginloader")
    if not ok or type(PluginLoader) ~= "table" then return nil end
    local loaded = PluginLoader.loaded_plugins
    if type(loaded) ~= "table" then return nil end

    local by_dir = {}
    for _i, inst in pairs(loaded) do
        if type(inst) == "table" then
            local dir = koplugin_dir_basename(inst.path)
            if dir and dir ~= "" then
                by_dir[dir] = inst
            end
            if type(inst.name) == "string" and inst.name ~= "" then
                by_dir[inst.name] = by_dir[inst.name] or inst
            end
        end
    end

    for _i, candidate in ipairs(koplugin_candidates(pkg)) do
        if by_dir[candidate] then
            return by_dir[candidate]
        end
    end
    return nil
end

-- Returns the QRMessage widget and screen, or nil on KOReader builds
-- without QR support.
local function qr_support()
    local ok_device, Device = pcall(require, "device")
    local ok_qr, QRMessage = pcall(require, "ui/widget/qrmessage")
    if ok_device and Device.screen and ok_qr and QRMessage then
        return QRMessage, Device.screen
    end
end

function App.can_show_qr_code()
    return qr_support() ~= nil
end

function App.show_qr_code(_self, url)
    local QRMessage, screen = qr_support()
    if not QRMessage or type(url) ~= "string" or url == "" then return false end
    UIManager:show(QRMessage:new{
        text = url,
        width = screen:getWidth(),
        height = screen:getHeight(),
    })
    return true
end

function App:open_external_link(url)
    local rows = {}
    local ok_device, Device = pcall(require, "device")
    if App.can_show_qr_code() then
        table.insert(rows, {
            icon = "qrcode",
            text = _("Show QR code"),
            callback = function() App.show_qr_code(self, url) end,
        })
    end
    local wallabag = koreader_plugin_instance({ plugin_module = "wallabag" })
    if wallabag and type(wallabag.onAddWallabagArticle) == "function" then
        table.insert(rows, {
            icon = "wallabag",
            text = _("Add to Wallabag"),
            callback = function() wallabag:onAddWallabagArticle(url) end,
        })
    end
    local can_open = ok_device and type(Device.canOpenLink) == "function"
        and select(2, pcall(Device.canOpenLink, Device)) == true
    if can_open then
        table.insert(rows, {
            icon = "browser",
            text = _("Open in browser"),
            callback = function() Device:openLink(url) end,
        })
    end
    Modals.actions(url, rows, { show_cancel = false, align = "left" })
    return true
end

local function plugin_has_delete_settings(inst)
    return type(inst) == "table"
        and type(inst.deletePluginSettings) == "function"
end

local function font_directory_for_package(pkg)
    local id = type(pkg) == "table" and pkg.id or nil
    if type(id) ~= "string" then return nil end
    local directory = id:gsub("^font[_-]+", ""):lower()
    return directory ~= "" and directory or nil
end

local function references_font_directory(value, directory)
    if type(value) ~= "string" or not directory then return false end
    local path = value:gsub("\\", "/"):lower()
    return path:find("fonts/" .. directory .. "/", 1, true) ~= nil
end

local function reset_font_references(value, directory, seen)
    if type(value) == "string" then
        if references_font_directory(value, directory) then
            return "NotoSans-Regular.ttf", true
        end
        return value, false
    end
    if type(value) ~= "table" then return value, false end
    seen = seen or {}
    if seen[value] then return value, false end
    seen[value] = true
    local changed = false
    for key, item in pairs(value) do
        local replacement, item_changed = reset_font_references(item, directory, seen)
        if item_changed then
            value[key] = replacement
            changed = true
        end
    end
    return value, changed
end

local function reset_settings_font_references(settings, directory)
    if type(settings) ~= "table" or type(settings.readSetting) ~= "function"
            or type(settings.saveSetting) ~= "function" then
        return false
    end
    local changed = false
    for _i, key in ipairs({
        "cre_font", "fallback_font", "monospace_font", "header_font",
        "cre_font_family_fonts", "font_ui_fallbacks", "footer",
    }) do
        local value = settings:readSetting(key)
        local replacement, value_changed = reset_font_references(value, directory)
        if value_changed then
            settings:saveSetting(key, replacement)
            changed = true
        end
    end
    if changed and type(settings.flush) == "function" then settings:flush() end
    return changed
end

-- A deleted font may still be selected by the active reader or by ZenOS's
-- library-wide font setting. Reset the persisted references first; removal is
-- deferred until the next ZenPM session, after KOReader restarts with defaults.
local function reset_active_font_before_uninstall(pkg)
    local directory = font_directory_for_package(pkg)
    if not directory then return false end
    local changed = false

    if reset_settings_font_references(rawget(_G, "G_reader_settings"), directory) then
        changed = true
    end

    local zen = koreader_plugin_instance({
        id = "zen-ui",
        plugin_module = "zenos",
        plugin_module_aliases = { "zen_ui" },
    })
    if zen and type(zen.config) == "table" then
        local _i, config_changed = reset_font_references(zen.config, directory)
        if config_changed then
            if type(zen.config.library_font) == "table" then
                zen.config.library_font.font_face = "default"
            end
            _G.__ZEN_UI_LIBRARY_FONT_CFG = zen.config.library_font
            if type(zen.saveConfig) == "function" then zen:saveConfig() end
            changed = true
        end
    end

    local ok_reader, ReaderUI = pcall(require, "apps/reader/readerui")
    local reader = ok_reader and ReaderUI and ReaderUI.instance or nil
    if reader and reset_settings_font_references(reader.doc_settings, directory) then
        changed = true
    end

    return changed
end

-- Locate a package's .koplugin directory on disk, even if the plugin is not
-- loaded (disabled, or only active in the other UI). Uses PluginLoader's own
-- discovery so we honour DEFAULT_PLUGIN_PATH and extra_plugin_paths.
local function find_koplugin_dir(pkg)
    if type(pkg) ~= "table" then return nil end
    local ok, PluginLoader = pcall(require, "pluginloader")
    if not ok or type(PluginLoader) ~= "table" or type(PluginLoader._discover) ~= "function" then
        return nil
    end
    local ok2, discovered = pcall(function() return PluginLoader:_discover() end)
    if not ok2 or type(discovered) ~= "table" then return nil end
    local by_key = {}
    for _i, d in ipairs(discovered) do
        if type(d) == "table" then
            if type(d.name) == "string" and d.name ~= "" then
                by_key[d.name] = by_key[d.name] or d.path
            end
            local base = koplugin_dir_basename(d.path)
            if base and base ~= "" then
                by_key[base] = by_key[base] or d.path
            end
        end
    end
    for _i, candidate in ipairs(koplugin_candidates(pkg)) do
        if by_key[candidate] then
            return by_key[candidate]
        end
    end
    return nil
end

-- Load a plugin's main.lua without requiring it to be active in this KOReader
-- session. KOReader temporarily prepends the plugin root to package.path when
-- loading plugins; do the same so plugins with require("lib/...") still load.
local function load_plugin_from_disk(dir_path)
    if type(dir_path) ~= "string" or dir_path == "" then return nil end
    local mainfile = dir_path .. "/main.lua"
    local package_path = package.path
    local package_cpath = package.cpath
    package.path = string.format("%s/?.lua;%s", dir_path, package_path)
    package.cpath = string.format("%s/lib/?.so;%s", dir_path, package_cpath)
    local ok, mod = pcall(dofile, mainfile)
    package.path = package_path
    package.cpath = package_cpath
    if not ok or type(mod) ~= "table" then return nil end
    return mod
end

-- Delete settings only through the plugin's explicit cleanup method. This
-- avoids guessing which generic settings files belong to a plugin.
local function delete_plugin_settings(plugin)
    if not plugin_has_delete_settings(plugin) then return end
    local ok_pl, PluginLoader = pcall(require, "pluginloader")
    if ok_pl and type(PluginLoader) == "table"
            and type(PluginLoader.deletePluginSettings) == "function" then
        pcall(function() PluginLoader:deletePluginSettings(plugin) end)
    else
        if type(plugin.deletePluginSettings) == "function" then
            pcall(function() plugin:deletePluginSettings() end)
        end
        if plugin.settings_file then
            os.remove(plugin.settings_file)
            os.remove(plugin.settings_file .. ".old")
        end
        if plugin.settings_key and G_reader_settings and G_reader_settings.delSetting then
            G_reader_settings:delSetting(plugin.settings_key)
        end
    end
end

-- Resolve a settings deleter before the backend uninstall purges the .koplugin
-- directory. The returned closure captures any loaded module from disk, so
-- deletePluginSettings can still run after the directory is removed.
local function resolve_plugin_settings_deleter(pkg)
    local dir_path = find_koplugin_dir(pkg)

    local inst = koreader_plugin_instance(pkg)
    if plugin_has_delete_settings(inst) then
        return function() delete_plugin_settings(inst) end
    end

    local mod = load_plugin_from_disk(dir_path)
    if plugin_has_delete_settings(mod) then
        return function() delete_plugin_settings(mod) end
    end
    return nil
end

-- The key KOReader stores in its plugins_disabled table is the .koplugin dir
-- basename. Prefer the on-disk directory (honours disabled/unloaded plugins),
-- fall back to the daemon-derived module name, then the package id/name.
local function plugin_disabled_key(pkg)
    local key = koplugin_dir_basename(find_koplugin_dir(pkg))
    if type(key) == "string" and key ~= "" then return key end
    key = pkg and (pkg.plugin_module or pkg.id or pkg.name)
    if type(key) == "string" and key ~= "" then return key end
    return nil
end

local function is_plugin_disabled(pkg)
    local key = plugin_disabled_key(pkg)
    if not key or not (G_reader_settings and G_reader_settings.readSetting) then
        return false
    end
    local disabled = G_reader_settings:readSetting("plugins_disabled")
    return type(disabled) == "table" and disabled[key] == true
end

-- Toggle a plugin the same way KOReader's PluginLoader does: flip the key in the
-- plugins_disabled table and flush. Takes effect on restart.
local function set_plugin_disabled(pkg, disabled)
    local key = plugin_disabled_key(pkg)
    if not key then return false, _("Could not resolve plugin name.") end
    if not (G_reader_settings and G_reader_settings.saveSetting) then
        return false, _("KOReader settings are unavailable.")
    end
    local t = G_reader_settings:readSetting("plugins_disabled")
    if type(t) ~= "table" then t = {} end
    if disabled then t[key] = true else t[key] = nil end
    G_reader_settings:saveSetting("plugins_disabled", t)
    G_reader_settings:flush()
    return true
end

local function patches_dir()
    local ok_ds, DataStorage = pcall(require, "datastorage")
    if ok_ds and DataStorage and DataStorage.getDataDir then
        return DataStorage:getDataDir() .. "/patches"
    end
    return nil
end

local function file_exists(path)
    if type(path) ~= "string" or path == "" then return false end
    local f = io.open(path, "r")
    if f then f:close() return true end
    return false
end

-- A userpatch is disabled the native way by appending .disabled to its filename.
local function is_patch_disabled(pkg)
    local asset = pkg and pkg.patch_asset
    local dir = patches_dir()
    if type(asset) ~= "string" or asset == "" or not dir then return false end
    local base = dir .. "/" .. asset
    return (not file_exists(base)) and file_exists(base .. ".disabled")
end

local function set_patch_disabled(asset, disabled)
    local dir = patches_dir()
    if type(asset) ~= "string" or asset == "" or not dir then
        return false, _("Could not resolve patch file.")
    end
    local base = dir .. "/" .. asset
    local off = base .. ".disabled"
    local from, to = base, off
    if not disabled then from, to = off, base end
    if not file_exists(from) then
        -- Already in target state (or missing); treat as success if target exists.
        if file_exists(to) then return true end
        return false, _("Patch file not found.")
    end
    local ok, err = os.rename(from, to)
    if not ok then return false, tostring(err or _("rename failed")) end
    return true
end

local function remove_patch_file(asset)
    local dir = patches_dir()
    if type(asset) ~= "string" or asset == "" or not dir then
        return false, _("Could not resolve patch file.")
    end
    local base = dir .. "/" .. asset
    if file_exists(base) then
        local ok, err = os.remove(base)
        return ok ~= nil, err
    end
    if file_exists(base .. ".disabled") then
        local ok, err = os.remove(base .. ".disabled")
        return ok ~= nil, err
    end
    return false, _("Patch file not found.")
end

function App:queue_count()
    return #(self.state.queue or {})
end

local function refresh_after_queue_change(app, open_queue)
    if open_queue then
        app:show_queue()
    else
        app:refresh()
    end
end

function App:set_package_updates_ignored(pkg, ignored, ignored_version)
    local id = Util.trim(tostring(pkg and (pkg.id or pkg.name) or ""))
    if id == "" then return false end
    ignored_version = ignored_version and Util.trim(tostring(ignored_version)) or nil
    if ignored_version == "" then ignored_version = nil end
    local ok, detail = self.client:set_package_updates_ignored(id, ignored, ignored_version)
    if not ok then
        Modals.info(_("Could not update the package preference: ") .. tostring(detail or _("request failed")))
        return false
    end
    for _i, candidate in ipairs(self.state.packages or {}) do
        if tostring(candidate.id or candidate.name or "") == id then
            candidate.update_ignored = ignored == true
                or (ignored_version ~= nil and tostring(candidate.latest_version or "") == ignored_version)
        end
    end
    if pkg then
        pkg.update_ignored = ignored == true
            or (ignored_version ~= nil and tostring(pkg.latest_version or "") == ignored_version)
    end
    self:refresh()
    return true
end

function App:toggle_package_updates(pkg)
    local setter = self.set_package_updates_ignored or App.set_package_updates_ignored
    return setter(self, pkg, not pkg.update_ignored)
end

function App:prompt_package_updates(pkg, ignored_callback)
    if pkg.update_ignored then
        return self:toggle_package_updates(pkg)
    end
    local version = Util.trim(tostring(pkg.latest_version or ""))
    if not pkg.update_available or version == "" then
        local ignored = self:toggle_package_updates(pkg)
        if ignored and ignored_callback then ignored_callback() end
        return ignored
    end
    Modals.ignore_updates(pkg,
        function()
            if self:set_package_updates_ignored(pkg, true) and ignored_callback then
                ignored_callback()
            end
        end,
        function()
            if self:set_package_updates_ignored(pkg, false, version) and ignored_callback then
                ignored_callback()
            end
        end
    )
    return true
end

-- Count the same items queue_all_updates would queue: icon packs use per-asset
-- update flags, and patch files sharing a package count once.
function App:installed_update_count()
    local count = 0
    local seen = {}
    for _i, pkg in ipairs(Models.installed_packages(self.state.packages)) do
        if pkg.installed and pkg.update_available and not pkg.update_ignored then
            local key = queue_key(pkg.id or pkg.name, pkg.icon_pack_asset)
            if not seen[key] then
                seen[key] = true
                count = count + 1
            end
        end
    end
    return count
end

function App:queue_all_updates()
    local queued = {}
    local added = 0
    local kindle_only_added = false
    for _i, entry in ipairs(self.state.queue) do
        queued[entry.key] = true
    end
    local packages = Models.installed_packages(self.state.packages)
    local function finish()
        local running = self.state.queue_running
        if added > 0 and (self.state.advanced or running) then
            local notice = _("Added to Queue")
            if kindle_only_added then
                notice = notice .. "\n" .. _([[This will install as a "book" on the Kindle homescreen.]])
            end
            Modals.info_for(notice, Constants.PACKAGE_NOTICE_SECONDS)
        end
        refresh_after_queue_change(self, not self.state.advanced and not running)
    end
    local add_next
    add_next = function(index)
        local pkg = packages[index]
        if not pkg then
            finish()
            return
        end
        if pkg.installed and pkg.update_available and not pkg.update_ignored then
            local key = queue_key(pkg.id or pkg.name, pkg.icon_pack_asset)
            if not queued[key] then
                if is_zenpm_package(pkg) then
                    if self:queue_self_update(pkg, { silent = true }) then
                        added = added + 1
                    end
                    queued[key] = true
                    add_next(index + 1)
                    return
                end
                if Models.is_direct_asset_package(pkg) then
                    if self:queue_package_action(pkg, "update", pkg.icon_pack_asset, { silent = true }) then
                        added = added + 1
                        kindle_only_added = kindle_only_added or package_is_kindle_only(pkg)
                    end
                    queued[key] = true
                    add_next(index + 1)
                    return
                end
                local asset = nil
                local ok, info = self.client:get_package_assets(pkg.id or pkg.name)
                local candidates = ok and type(info) == "table" and info.needs_choice
                    and type(info.candidates) == "table" and info.candidates or nil
                if candidates and #candidates > 0 and not Models.is_direct_asset_package(pkg) then
                    self:choose_package_asset(pkg, "update", candidates, nil, {
                        silent = true,
                        on_queued = function(was_added)
                            if was_added then
                                added = added + 1
                                kindle_only_added = kindle_only_added or package_is_kindle_only(pkg)
                            end
                            queued[key] = true
                            add_next(index + 1)
                        end,
                        on_cancel = finish,
                    })
                    return
                end
                if ok and type(info) == "table" and info.auto and info.auto ~= "" then
                    asset = info.auto
                end
                if self:queue_package_action(pkg, "update", asset, {
                    silent = true,
                    release = not package_uses_source(pkg) and pkg.latest_release or nil,
                }) then
                    added = added + 1
                    kindle_only_added = kindle_only_added or package_is_kindle_only(pkg)
                end
                queued[key] = true
            end
        end
        add_next(index + 1)
    end
    add_next(1)
end

function App:queue_entry_for(pkg, action, asset, opts)
    local id = pkg and (pkg.id or pkg.name)
    if not id then return nil end
    opts = opts or {}
    local is_patch = Models.is_patch_package(pkg)
    local is_icon_pack = Models.is_icon_pack_package(pkg)
    local is_direct_asset = Models.is_direct_asset_package(pkg)
    local display_name = is_patch and asset and asset ~= ""
        and (_("patch") .. " " .. tostring(asset))
        or package_title(pkg, id)
    return {
        key = queue_key(id, (is_patch or is_icon_pack) and asset or nil),
        id = id,
        pkg = pkg,
        name = display_name,
        action = action,
        asset = asset,
        -- Kindle-only packages run repository scripts; a release tag would
        -- incorrectly force GitHub release resolution.
        release = not package_is_kindle_only(pkg) and opts.release or nil,
        is_patch = is_patch,
        is_icon_pack = is_icon_pack,
        prompt_restart = (package_is_koreader_plugin(pkg) or is_patch or is_icon_pack)
            and (action_installs_package(action) or action == "uninstall"),
        settings_deleter = action == "uninstall" and not is_patch and not is_direct_asset
            and resolve_plugin_settings_deleter(pkg) or nil,
    }
end

function App:queue_package_action(pkg, action, asset, opts)
    opts = opts or {}
    local open_queue = not self.state.advanced and not opts.silent
    if action == "update" and is_zenpm_package(pkg) then
        return self:queue_self_update(pkg, opts)
    end
    if action_installs_package(action) and not opts.conflict_confirmed then
        local conflicts = self:conflicting_packages(pkg)
        local zen_ui_warning = Models.is_patch_package(pkg) and self:zen_ui_installed()
        if zen_ui_warning or #conflicts > 0 then
            local names = {}
            for _i, conflict in ipairs(conflicts) do
                table.insert(names, package_title(conflict, conflict.id or _("Package")))
            end
            local message = zen_ui_warning and _("ZenOS is installed. Most patches should not be used with ZenOS.") or ""
            if #names > 0 then
                local conflict_message = string.format(
                    _("%s conflicts with %s. They should not be used together. Install anyway?"),
                    package_title(pkg, pkg.id or _("Package")),
                    table.concat(names, ", ")
                )
                message = message ~= "" and message .. "\n\n" .. conflict_message or conflict_message
            else
                message = message .. "\n\n" .. _("Install anyway?")
            end
            Modals.confirm(
                message,
                _("Install anyway"),
                function()
                    opts.conflict_confirmed = true
                    self:queue_package_action(pkg, action, asset, opts)
                end,
                true
            )
            return false
        end
    end
    local entry = self:queue_entry_for(pkg, action, asset, opts)
    if not entry then
        Modals.info(_("Package has no id."))
        return false
    end
    if self.state.queue_running then
        return self:add_to_running_queue(entry, opts)
    end
    for index, queued in ipairs(self.state.queue) do
        if queued.key == entry.key then
            self.state.queue[index] = entry
            if not opts.silent and not open_queue then
                Modals.info_for(queue_notice(pkg, action), Constants.PACKAGE_NOTICE_SECONDS)
            end
            refresh_after_queue_change(self, open_queue)
            return true
        end
    end
    table.insert(self.state.queue, entry)
    if not opts.silent and not open_queue then
        Modals.info_for(queue_notice(pkg, action), Constants.PACKAGE_NOTICE_SECONDS)
    end
    refresh_after_queue_change(self, open_queue)
    return true
end

function App:queue_self_update(pkg, opts)
    opts = opts or {}
    local id = pkg and (pkg.id or pkg.name)
    if not id then return false end
    local reinstall = opts.reinstall == true
    local open_queue = not self.state.advanced and not opts.silent
    local entry = {
        key = queue_key(id, nil),
        id = id,
        pkg = pkg,
        name = package_title(pkg, _("ZenPM")),
        action = reinstall and "reinstall" or "update",
        release = opts.release,
        self_update = not reinstall,
        self_reinstall = reinstall,
    }
    if self.state.queue_running then
        return self:add_to_running_queue(entry, opts)
    end
    for index, queued in ipairs(self.state.queue) do
        if queued.key == entry.key then
            self.state.queue[index] = entry
            refresh_after_queue_change(self, open_queue)
            return true
        end
    end
    table.insert(self.state.queue, entry)
    if not opts.silent and not open_queue then
        Modals.info_for(queue_notice(pkg, entry.action), Constants.PACKAGE_NOTICE_SECONDS)
    end
    refresh_after_queue_change(self, open_queue)
    return true
end

-- While the queue runs, a new action joins it instead of waiting: it runs
-- after the actions already waiting, before a ZenPM self-update (which
-- restarts ZenPM). If the queue is already finishing, it runs in a new pass
-- once the queue has finished.
function App:add_to_running_queue(entry, opts)
    opts = opts or {}
    local function already_running(batch)
        local running = batch and not batch.finishing and batch.operations[batch.index]
        if running and running.key == entry.key then
            Modals.info_for(string.format(_("%s is already in progress."), entry.name or _("Package")),
                Constants.PACKAGE_NOTICE_SECONDS)
            return true
        end
    end
    if already_running(self.active_batch) then return false end

    local function join(live)
        if not live or live.finishing or live.stop_requested then
            entry.auto_queued = true
            if self.state.queue_running then
                -- The queue's finish runs it.
                self.queue_rerun = true
            else
                -- The queue finished while this waited for its asset.
                self:confirm_queue(function(queued) return queued.auto_queued end)
            end
            return
        end
        local operations = live.operations
        for index = live.index + 1, #operations do
            if operations[index].key == entry.key then
                operations[index] = entry
                return
            end
        end
        local at = #operations + 1
        if not (entry.self_update or entry.self_reinstall) then
            for index = live.index + 1, #operations do
                if operations[index].self_update or operations[index].self_reinstall then
                    at = index
                    break
                end
            end
        end
        table.insert(operations, at, entry)
        -- The banner counts the queue's actions.
        App.repaint_package_progress(self)
    end
    self:prepare_queue_assets({ entry }, 1, function()
        -- The queue may have advanced while the build picker was open.
        local live = self.active_batch
        if already_running(live) then return end
        local at = #self.state.queue + 1
        for index, queued in ipairs(self.state.queue) do
            if queued.key == entry.key then
                at = index
                break
            end
        end
        self.state.queue[at] = entry
        join(live)
        if not opts.silent then
            Modals.info_for(queue_notice(entry.pkg, entry.action), Constants.PACKAGE_NOTICE_SECONDS)
        end
        self:refresh()
    end, function() end)
    return true
end

function App:queue_self_reinstall(pkg, release, opts)
    opts = opts or {}
    opts.reinstall = true
    opts.release = release
    return self:queue_self_update(pkg, opts)
end

local function conflict_set(pkg)
    local set = {}
    for _i, id in ipairs(type(pkg and pkg.conflicts) == "table" and pkg.conflicts or {}) do
        id = Util.trim(tostring(id or "")):lower()
        if id ~= "" then
            set[id] = true
        end
    end
    return set
end

function App:conflicting_packages(pkg)
    local id = package_id(pkg)
    if id == "" then return {} end

    local present = {}
    for _i, candidate in ipairs(self.state.packages or {}) do
        local candidate_id = package_id(candidate)
        if candidate_id ~= "" and candidate_id ~= id
            and (candidate.installed or #(candidate.installed_assets or {}) > 0) then
            present[candidate_id] = candidate
        end
    end
    for _i, queued in ipairs(self.state.queue or {}) do
        local candidate_id = package_id(queued.pkg)
        if candidate_id ~= "" and candidate_id ~= id then
            if action_installs_package(queued.action) then
                present[candidate_id] = queued.pkg
            elseif queued.action == "uninstall" then
                present[candidate_id] = nil
            end
        end
    end

    local target_conflicts = conflict_set(pkg)
    local conflicts = {}
    for candidate_id, candidate in pairs(present) do
        if (target_conflicts[candidate_id] or conflict_set(candidate)[id])
            and not self:package_disabled(candidate) then
            table.insert(conflicts, candidate)
        end
    end
    table.sort(conflicts, function(a, b)
        return package_title(a, a.id or "") < package_title(b, b.id or "")
    end)
    return conflicts
end

function App:zen_ui_installed()
    for _i, candidate in ipairs(self.state.packages or {}) do
        if package_id(candidate) == "zen-ui" and candidate.installed then
            return true
        end
    end
    return false
end

local function installed_image_path(app, pkg)
    local kind = Util.trim(tostring(pkg and pkg.category or "")):lower():gsub("[%s_%-]+", "")
    if kind ~= "wallpapers" and kind ~= "screensavers" then return nil end
    local asset = Util.trim(tostring(pkg and pkg.installed_asset or ""))
    if asset == "" or asset:find("/", 1, true) or asset:find("\\", 1, true) then return nil end
    local root = app.daemon and type(app.daemon.koreader_data_dir) == "function"
        and app.daemon:koreader_data_dir() or ""
    if root == "" then return nil end
    return root .. "/resources/" .. kind .. "/" .. asset, kind
end

local function installed_image_target(kind)
    return kind == "wallpapers" and _("ZenOS library background")
        or _("KOReader sleep screen")
end

local function png_has_alpha(path)
    local file = io.open(path, "rb")
    if not file then return false end
    local header = file:read(26)
    file:close()
    if not header or header:sub(1, 8) ~= "\137PNG\r\n\26\n" then return false end
    local color_type = header:byte(26)
    return color_type == 4 or color_type == 6
end

local function installed_image_target_available(app, kind)
    if kind == "screensavers" then
        local settings = rawget(_G, "G_reader_settings")
        return Device:supportsScreensaver() and settings and type(settings.saveSetting) == "function"
    end

    local zen_pkg = Models.find_package(app.state.packages, "zen-ui")
    local zen = zen_pkg and not app:package_disabled(zen_pkg)
        and koreader_plugin_instance(zen_pkg) or nil
    return zen and type(zen.config) == "table" and type(zen.saveConfig) == "function"
end

local function installed_image_prompt_kind(app, pkg)
    if not (pkg and pkg.installed) then return nil end
    local path, kind = installed_image_path(app, pkg)
    return path and (installed_image_target_available(app, kind)
        or kind == "screensavers" and not Device:supportsScreensaver()) and kind or nil
end

local function installed_image_is_active(app, pkg, target_kind)
    local path, kind = installed_image_path(app, pkg)
    if not path then return false end
    kind = target_kind or kind
    if kind == "screensavers" then
        local settings = rawget(_G, "G_reader_settings")
        return settings and type(settings.readSetting) == "function"
            and settings:readSetting("screensaver_type") == "document_cover"
            and settings:readSetting("screensaver_document_cover") == path
    end

    local zen = koreader_plugin_instance(Models.find_package(app.state.packages, "zen-ui"))
    local background = zen and type(zen.config) == "table" and zen.config.library_background
    return type(background) == "table" and background.enabled == true and background.path == path
end

function App:apply_installed_image(pkg, target_kind)
    local path, kind = installed_image_path(self, pkg)
    if not path then return false, _("Installed image path is unavailable.") end
    kind = target_kind or kind
    if kind == "screensavers" then
        if not Device:supportsScreensaver() then
            return false, _("This device does not support screensavers.")
        end
        local settings = rawget(_G, "G_reader_settings")
        if not (settings and type(settings.saveSetting) == "function") then
            return false, _("KOReader settings are unavailable.")
        end
        settings:saveSetting("screensaver_type", "document_cover")
        settings:saveSetting("screensaver_document_cover", path)
        if png_has_alpha(path) then
            settings:saveSetting("screensaver_img_background", "none")
        end
        if type(settings.flush) == "function" then settings:flush() end
        return true
    end

    local zen_pkg = Models.find_package(self.state.packages, "zen-ui")
    local zen = koreader_plugin_instance(zen_pkg)
    if not (zen and type(zen.config) == "table" and type(zen.saveConfig) == "function") then
        return false, _("ZenOS must be enabled to set its library background.")
    end
    local background = type(zen.config.library_background) == "table"
        and zen.config.library_background or { opacity = 100 }
    background.enabled = true
    background.path = path
    zen.config.library_background = background
    local ok, err = pcall(zen.saveConfig, zen)
    if not ok then return false, tostring(err) end
    local home = type(zen._zen_shared) == "table" and zen._zen_shared.home or nil
    if home and type(home.rebuildActive) == "function" then home.rebuildActive() end
    return true
end

local function apply_installed_image_choice(app, pkg, on_done, target_kind)
    local ok, err = app:apply_installed_image(pkg, target_kind)
    if target_kind then
        local message
        if ok then
            message = target_kind == "wallpapers" and _("Wallpaper set successfully.")
                or _("Screensaver set successfully.")
        else
            message = (target_kind == "wallpapers" and _("Could not set wallpaper: ")
                or _("Could not set screensaver: ")) .. tostring(err)
        end
        Modals.notice(message)
        on_done()
        return
    end
    if ok then
        on_done()
        return
    end
    Modals.actions(_("Could not apply image: ") .. tostring(err), {
        { text = _("Continue"), callback = on_done },
    }, { show_cancel = false })
end

local function prompt_unsupported_screensaver(app, pkg, on_done)
    Modals.close_status()
    local can_wallpaper = installed_image_target_available(app, "wallpapers")
    Modals.actions(_("This device does not support screensavers."), can_wallpaper and {
        {
            text = _("Set as wallpaper"),
            callback = function()
                apply_installed_image_choice(app, pkg, on_done, "wallpapers")
            end,
        },
    } or { { text = _("Continue"), callback = on_done } }, {
        cancel_callback = on_done,
        show_cancel = can_wallpaper == true,
    })
    return true
end

function App:prompt_installed_image(pkg, on_done)
    local kind = installed_image_prompt_kind(self, pkg)
    if not kind then return false end
    on_done = on_done or function() end
    if kind == "screensavers" and not Device:supportsScreensaver() then
        return prompt_unsupported_screensaver(self, pkg, on_done)
    end
    Modals.close_status()
    local name = package_title(pkg, pkg.installed_asset or _("Image"))
    local prompt = kind == "screensavers" and string.format(_("Do you want to set %s as the screensaver?"), name)
        or string.format(_("Set %s as the %s?"), name, installed_image_target(kind))
    Modals.actions(prompt, {
        {
            text = _("Set image"),
            callback = function()
                apply_installed_image_choice(self, pkg, on_done)
            end,
        },
    }, { cancel_callback = on_done })
    return true
end

function App:prompt_installed_image_target(pkg, on_done)
    if not (pkg and pkg.installed and installed_image_path(self, pkg)) then return false end
    on_done = on_done or function() end
    if not Device:supportsScreensaver() then
        return prompt_unsupported_screensaver(self, pkg, on_done)
    end
    local rows = {}
    for _i, target in ipairs({
        { kind = "wallpapers", text = _("Set as wallpaper") },
        { kind = "screensavers", text = _("Set as screensaver") },
    }) do
        if installed_image_target_available(self, target.kind) then
            local choice = target
            table.insert(rows, {
                text = choice.text,
                callback = function()
                    apply_installed_image_choice(self, pkg, on_done, choice.kind)
                end,
            })
        end
    end
    if #rows == 0 then return false end
    local name = package_title(pkg, pkg.installed_asset or _("Image"))
    Modals.close_status()
    Modals.actions(string.format(_("Set %s as:"), name), rows, { cancel_callback = on_done })
    return true
end

function App:prompt_installed_images(ids, on_done)
    on_done = on_done or function() end
    local groups = { wallpapers = {}, screensavers = {} }
    for _i, id in ipairs(ids or {}) do
        local pkg = Models.find_package(self.state.packages, id)
        local kind = installed_image_prompt_kind(self, pkg)
        if kind then table.insert(groups[kind], pkg) end
    end

    local kinds = { "wallpapers", "screensavers" }
    local function prompt(index)
        local kind = kinds[index]
        if not kind then
            on_done()
            return
        end
        local candidates = groups[kind]
        if #candidates == 0 then
            prompt(index + 1)
            return
        end
        local continue = function() prompt(index + 1) end
        if #candidates == 1 then
            if not self:prompt_installed_image(candidates[1], continue) then continue() end
            return
        end

        local fallback = kind == "screensavers" and not Device:supportsScreensaver()
        if fallback and not installed_image_target_available(self, "wallpapers") then
            prompt_unsupported_screensaver(self, candidates[1], continue)
            return
        end
        local rows = {}
        for _i, pkg in ipairs(candidates) do
            local candidate = pkg
            table.insert(rows, {
                text = package_title(candidate, candidate.installed_asset or _("Image")),
                callback = function()
                    apply_installed_image_choice(self, candidate, continue, fallback and "wallpapers" or nil)
                end,
            })
        end
        Modals.close_status()
        Modals.actions(fallback and _("This device does not support screensavers. Set one as wallpaper instead:")
            or string.format(_("Choose a %s"), installed_image_target(kind)), rows, {
            cancel_callback = continue,
        })
    end
    prompt(1)
end

function App:prompt_installed_icon_packs(operations, on_done)
    local zen_pkg = Models.find_package(self.state.packages, "zen-ui")
    local zen = zen_pkg and not self:package_disabled(zen_pkg)
        and koreader_plugin_instance(zen_pkg) or nil
    -- ZenOS 5.0 module name, then the one earlier releases use.
    local IconPacks = package.loaded["common/ui/icons/icon_packs"] or package.loaded["common/icon_packs"]
    if not (zen and type(zen.config) == "table" and type(zen.saveConfig) == "function"
        and type(IconPacks) == "table" and type(IconPacks.scan) == "function") then
        return false
    end
    local installed_packs = {}
    for _i, pack in ipairs(IconPacks.scan().packs or {}) do
        installed_packs[pack.id] = pack
    end
    local packs = {}
    for _i, op in ipairs(operations or {}) do
        local pkg = Models.find_package(self.state.packages, op.id)
        if action_installs_package(op.action) and Models.is_icon_pack_package(pkg) then
            local id = pkg.installed_icon_pack_ids and pkg.installed_icon_pack_ids[op.asset]
            if installed_packs[id] then table.insert(packs, installed_packs[id]) end
        end
    end
    if #packs == 0 then return false end
    on_done = on_done or function() end
    local function prompt(index)
        local choice = packs[index]
        if not choice then
            on_done()
            return
        end
        local continue = function() prompt(index + 1) end
        Modals.close_status()
        Modals.actions(string.format(_("Do you want to use %s now?"), choice.name), { {
            text = _("Use icon pack"),
            callback = function()
                local previous_features, previous_custom = zen.config.features, zen.config.custom_icons
                local features = type(previous_features) == "table" and previous_features or {}
                local custom = type(previous_custom) == "table" and previous_custom or {}
                local enabled, active_pack = features.custom_icons_enabled, custom.active_pack
                features.custom_icons_enabled = true
                custom.active_pack = choice.id
                zen.config.features, zen.config.custom_icons = features, custom
                local ok, err = pcall(zen.saveConfig, zen)
                if not ok then
                    features.custom_icons_enabled, custom.active_pack = enabled, active_pack
                    zen.config.features, zen.config.custom_icons = previous_features, previous_custom
                    Modals.actions(_("Could not activate icon pack: ") .. tostring(err), {
                        { text = _("Continue"), callback = continue },
                    }, { show_cancel = false })
                    return
                end
                continue()
            end,
        } }, { cancel_callback = continue })
    end
    prompt(1)
    return true
end

function App:clear_queue()
    if self.state.queue_running then return end
    self.state.queue = {}
    if self.state.page == "queue" then
        self:close_queue()
    else
        self:refresh()
    end
end

function App:confirm_clear_queue()
    if self.state.queue_running or self:queue_count() == 0 then return end
    Modals.confirm(
        _("Are you sure you want to clear the queue?"),
        _("Clear"),
        function() self:clear_queue() end
    )
end

function App:show_queue()
    if self.state.page ~= "queue" then
        self.state.queue_origin = {
            page = self.state.page,
            active_tab = self.state.active_tab,
        }
    end
    self.state.page = "queue"
    self:reset_scroll("queue")
    self:refresh()
end

-- The queue page can be left while the queue runs: it runs in the background.
function App:close_queue()
    local origin = self.state.queue_origin or {}
    self.state.queue_origin = nil
    self.state.page = origin.page or "home"
    self.state.active_tab = origin.active_tab or self.state.active_tab or "home"
    self:refresh()
end

function App:remove_queue_entry(entry)
    for index, queued in ipairs(self.state.queue) do
        if queued == entry then
            table.remove(self.state.queue, index)
            return #self.state.queue == 0
        end
    end
    return false
end

function App:confirm_remove_queue_entry(entry)
    if self.state.queue_running then return end
    Modals.confirm(
        string.format(_("Remove %s from queue?"), entry.name or _("Package")),
        _("Remove"),
        function()
            if self:remove_queue_entry(entry) and self.state.page == "queue" then
                self:close_queue()
            else
                self:refresh()
            end
        end
    )
end

function App:show_queue_entry_modify(entry)
    if self.state.queue_running or not entry or not entry.pkg then return end
    local pkg = entry.pkg
    local remove_queue = function() self:confirm_remove_queue_entry(entry) end
    local toggle_queued_update = function()
        self:prompt_package_updates(pkg, function()
            if self:remove_queue_entry(entry) and self.state.page == "queue" then
                self:close_queue()
            else
                self:refresh()
            end
        end)
    end
    if entry.self_update or entry.self_reinstall then
        Modals.package_modify(pkg, {
            title_icon = self:package_icon_file(pkg),
            remove_queue = remove_queue,
            updates_ignored = entry.self_update and pkg.update_ignored == true or nil,
            toggle_updates = entry.self_update and toggle_queued_update or nil,
        })
        return
    end
    if entry.is_patch or entry.is_icon_pack then
        Modals.package_modify(pkg, {
            title_icon = self:package_icon_file(pkg),
            remove_queue = remove_queue,
            uninstall = entry.action ~= "uninstall" and function()
                self:queue_package_action(pkg, "uninstall", entry.asset, nil)
            end or nil,
        })
        return
    end
    if not pkg.installed then
        local actions = {
            {
                text = _("Remove from queue"),
                callback = remove_queue,
            },
        }
        if entry.action ~= "install" then
            table.insert(actions, {
                text = _("Install"),
                callback = function()
                    self:confirm_package_action(pkg, "install")
                end,
            })
        end
        Modals.actions(Models.package_display_name(pkg, _("Package")), actions)
        return
    end
    local queued_update = entry.action == "update"
    Modals.package_modify(pkg, {
        title_icon = self:package_icon_file(pkg),
        remove_queue = remove_queue,
        update = entry.action ~= "update" and pkg.update_available and function()
            self:confirm_package_action(pkg, "update")
        end or nil,
        reinstall = entry.action ~= "reinstall" and package_is_kindle_only(pkg) and function()
            self:confirm_package_action(pkg, "reinstall")
        end or nil,
        updates_ignored = queued_update and pkg.update_ignored == true or nil,
        toggle_updates = queued_update and toggle_queued_update or nil,
        downgrade = (Models.has_version_history(pkg)
            or (self.state.direct_github and package_supports_direct_github(pkg)))
            and not package_is_kindle_only(pkg) and function()
            self:prompt_package_versions(pkg)
        end or nil,
        uninstall = entry.action ~= "uninstall" and function()
            self:confirm_package_action(pkg, "uninstall")
        end or nil,
    })
end

-- Counts the actions a batch cancelled or, once the queue was cancelled,
-- never ran. All of them are still queued.
function App.queue_cancelled_count(batch)
    local count = #(batch.cancelled or {})
    if batch.stop_requested and type(batch.operations) == "table" and batch.index then
        count = count + math.max(0, #batch.operations - batch.index + 1)
    end
    return count
end

function App:queue_result_text(batch)
    local succeeded = #batch.succeeded
    local failed = #batch.failed
    local cancelled = App.queue_cancelled_count(batch)
    if failed == 0 and cancelled == 0 then
        return string.format(_("Queue completed: %d succeeded."), succeeded)
    end
    local summary
    if cancelled == 0 then
        summary = string.format(_("Queue completed: %d succeeded, %d failed."), succeeded, failed)
    elseif batch.stop_requested then
        summary = string.format(_("Queue cancelled: %d succeeded, %d failed, %d cancelled."), succeeded, failed, cancelled)
    else
        summary = string.format(_("Queue completed: %d succeeded, %d failed, %d cancelled."), succeeded, failed, cancelled)
    end
    local failures = {}
    for _i, failure in ipairs(batch.failed) do
        local entry = failure.entry or {}
        local name = entry.name or entry.id or _("Package")
        local detail = failure.detail
        if not detail or detail == "" then
            detail = _("Check the debug log for details.")
        end
        table.insert(failures, name .. ": " .. detail)
    end
    if cancelled > 0 then
        table.insert(failures, _("Cancelled actions are still in the queue."))
    end
    return summary .. "\n\n" .. table.concat(failures, "\n\n")
end

function App:refresh_queue_package_state()
    local ok, packages = self:load_packages(false, true)
    if not ok then return end
    self.state.packages = packages
    local installed = Models.installed_packages(packages)
    self.state.installed_packages = installed
    -- The queue page lists installed packages behind it. Any other page the
    -- reader moved to while the queue ran is reloaded when the queue ends.
    if self.state.page ~= "queue" then return end
    local visible = Models.visible_installed_packages(
        installed, self.state.filters.installed, self.state.installed_folder, self.state.show_kindle_scriptlets)
    self.state.visible_packages = self:sorted_packages(
        self.state.installed_folder and "installed_images" or "installed", visible)
end

-- The queue page closes when the queue finishes, but only if it is the page
-- on screen: the reader may have moved on while the queue ran.
local function leave_queue_page(app)
    if app.state.page == "queue" then app:close_queue() end
end

local function install_running(state)
    local progress = state and state.package_progress
    return state and (state.queue_running or progress and progress.op.action ~= "check")
end

-- Closing ZenPM stops the Android backend, but not while the queue runs on
-- it: that waits until the queue is done.
function App:stop_backend_if_idle()
    if self.view or install_running(self.state) then return end
    App.restore_koreader_exit(self)
    if self.release_when_idle then
        self.release_when_idle()
        self.release_when_idle = nil
    end
    if not self.stop_backend_when_idle then return end
    self.stop_backend_when_idle = nil
    if self.daemon and type(self.daemon.is_android) == "function" and self.daemon:is_android() then
        self.daemon:stop_standalone_backend()
        self.backend_ready = false
    end
end

-- Runs what waited for the queue to end: stopping the Android backend and a
-- restart asked for while it ran. Returns true when KOReader restarts.
function App:after_queue()
    App.stop_backend_if_idle(self)
    local restart = self.restart_after_queue
    if not restart then return false end
    self.restart_after_queue = nil
    App.restart_koreader(self, restart.reopen)
    return true
end

function App:finish_queue_batch(batch)
    App.clear_package_progress(self)
    self:refresh_queue_package_state()

    local function finish()
        local result = self:queue_result_text(batch)
        if batch.warning then result = result .. "\n\n" .. batch.warning end
        local queue_completed = #batch.failed == 0 and App.queue_cancelled_count(batch) == 0
        local on_queue_page = self.state.page == "queue"
        self.state.queue_running = false
        if self.active_batch == batch then self.active_batch = nil end
        -- Actions that came in as the queue was finishing run now.
        if self.queue_rerun then
            self.queue_rerun = nil
            UIManager:nextTick(function()
                self:confirm_queue(function(entry) return entry.auto_queued end)
                -- Nothing started (e.g. offline): the queue is done.
                if not self.state.queue_running then App.after_queue(self) end
            end)
        else
            if self.restart_after_queue and not queue_completed then
                -- Something failed: say what before restarting, in the
                -- restart prompt below.
                self.restart_after_queue = nil
                batch.prompt_restart = true
            end
            if App.after_queue(self) then return end
        end
        if not on_queue_page and self.view then
            -- The reader browsed on while the queue ran: show what changed.
            self:reload_current_page()
        end
        self:refresh()
        if batch.prompt_restart then
            Modals.restart_koreader(result .. "\n\n" .. _("Restart KOReader to apply the changes."), function(reopen_after_restart)
                self:restart_koreader(reopen_after_restart)
            end, queue_completed and function()
                leave_queue_page(self)
            end or nil)
        else
            if queue_completed then
                if on_queue_page then
                    leave_queue_page(self)
                    self:reload_current_page()
                end
                Modals.notice(result)
            elseif #batch.failed == 0 then
                Modals.notice(result)
            else
                Modals.confirm(result, nil, function() end)
            end
        end
    end

    local function finish_prompts(index)
        local cleanup = batch.settings_cleanup[index]
        if cleanup then
            Modals.plugin_settings_cleanup(cleanup.name .. " " .. _("uninstalled successfully.\n\nRemove plugin settings?"), function(remove_settings)
                if remove_settings then cleanup.callback() end
                finish_prompts(index + 1)
            end)
            return
        end
        self:prompt_installed_images(batch.image_installs, function()
            if not batch.icon_pack_installed or not self:prompt_installed_icon_packs(batch.succeeded, finish) then finish() end
        end)
    end
    finish_prompts(1)
end

local function record_cancelled(batch, entry)
    batch.cancelled = batch.cancelled or {}
    table.insert(batch.cancelled, entry)
end

-- True while ZenPM is closed and a book is open: an action that closes the
-- book must not do so under the reader.
local function book_open_without_zenpm(app)
    return not app.view and require("apps/reader/readerui").instance ~= nil
end

-- A queued update must leave the reader's book open while ZenPM is hidden.
-- Nothing has started yet, so cancellation is entirely local.
local function wait_for_book(self, op, batch, start)
    local function retry()
        if op.cancel_requested or (type(batch) == "table" and batch.stop_requested) then
            self.busy = false
            op.cancelled = true
            if op.on_result then
                op.on_result(false, _("Cancelled."), op)
            end
            return
        end
        if not book_open_without_zenpm(self) then
            op.waiting_for_book = nil
            start()
            return
        end
        if not op.waiting_for_book then
            op.waiting_for_book = true
            App.repaint_package_progress(self)
        end
        UIManager:scheduleIn(Constants.BOOK_CLOSE_WAIT_SECONDS or 5, retry)
    end

    retry()
end

function App:run_next_queue_operation(batch)
    local entry = batch.operations[batch.index]
    -- A cancelled queue leaves the actions it did not run queued.
    if not entry or batch.stop_requested then
        -- Actions added from now on wait for a new pass.
        batch.finishing = true
        self:finish_queue_batch(batch)
        return
    end
    local position = batch.index
    if entry.self_update or entry.self_reinstall then
        local function complete(succeeded, detail, cancelled)
            if succeeded then
                self:remove_queue_entry(entry)
                table.insert(batch.succeeded, entry)
                batch.prompt_restart = detail ~= nil
            elseif cancelled then
                record_cancelled(batch, entry)
            else
                table.insert(batch.failed, { entry = entry, detail = detail })
            end
            batch.index = batch.index + 1
            UIManager:nextTick(function()
                self:run_next_queue_operation(batch)
            end)
        end
        if entry.self_reinstall then
            self:run_package_action(entry.pkg, "uninstall", nil, nil, {
                batch = batch,
                status_prefix = string.format(_("Queue %d/%d: "), position, #batch.operations),
                on_result = function(succeeded, detail, op)
                    if not succeeded then
                        complete(false, detail, op and op.cancelled)
                        return
                    end
                    self:apply_update(entry.release, function(installed, version)
                        complete(installed, version)
                    end)
                end,
            })
        elseif book_open_without_zenpm(self) then
            local op = {
                id = entry.id, name = entry.name, action = "update",
                on_result = function(ok, detail, result) complete(ok, detail, result.cancelled) end,
            }
            self.busy = true
            App.set_package_progress(self, op, batch)
            wait_for_book(self, op, batch, function()
                self.busy = false
                self:apply_update(complete)
            end)
        else
            self:apply_update(complete)
        end
        return
    end
    self:run_package_action(entry.pkg, entry.action, entry.asset, nil, {
        batch = batch,
        release = entry.release,
        settings_deleter = entry.settings_deleter,
        queue_entry = entry,
        status_prefix = string.format(_("Queue %d/%d: "), position, #batch.operations),
        on_result = function(succeeded, detail, op)
            if succeeded then
                self:remove_queue_entry(entry)
                table.insert(batch.succeeded, entry)
                if entry.action == "uninstall" and type(entry.settings_deleter) == "function" then
                    table.insert(batch.settings_cleanup, { name = entry.name, callback = entry.settings_deleter })
                end
                if entry.prompt_restart then batch.prompt_restart = true end
                if detail and detail ~= "" then batch.warning = detail end
                if entry.action == "install" and Models.is_image_asset_package(entry.pkg) then
                    batch.image_installs = batch.image_installs or {}
                    table.insert(batch.image_installs, entry.id)
                end
                if action_installs_package(entry.action) and Models.is_icon_pack_package(entry.pkg) then
                    batch.icon_pack_installed = true
                end
            elseif op and op.cancelled then
                record_cancelled(batch, entry)
            else
                table.insert(batch.failed, { entry = entry, detail = detail })
            end
            batch.index = batch.index + 1
            UIManager:nextTick(function()
                self:run_next_queue_operation(batch)
            end)
        end,
    })
end

-- on_cancel runs when no build can be chosen; without it the queue stops.
function App:prepare_queue_assets(operations, index, on_ready, on_cancel)
    local entry = operations[index]
    local function give_up()
        if on_cancel then
            on_cancel()
            return
        end
        self.state.queue_running = false
        self.active_batch = nil
        App.after_queue(self)
        self:refresh()
    end
    if not entry then
        on_ready()
        return
    end
    if entry.self_update or entry.self_reinstall or not action_installs_package(entry.action) or (entry.asset and entry.asset ~= "") then
        self:prepare_queue_assets(operations, index + 1, on_ready, on_cancel)
        return
    end

    local ok, info = self.client:get_package_assets(entry.id)
    if not ok then
        give_up()
        Modals.info(_("Could not determine which build to install: ") .. tostring(info))
        return
    end
    if type(info) ~= "table" or not info.needs_choice then
        if type(info) == "table" and info.auto and info.auto ~= "" then
            entry.asset = info.auto
        end
        self:prepare_queue_assets(operations, index + 1, on_ready, on_cancel)
        return
    end

    local rows = {}
    for _i, asset in ipairs(info.candidates or {}) do
        local name = asset.asset
        if name and name ~= "" then
            local label = name
            if asset.arch and asset.arch ~= "" then
                label = tostring(asset.arch) .. " — " .. name
            end
            table.insert(rows, {
                text = label,
                callback = function()
                    entry.asset = name
                    self:prepare_queue_assets(operations, index + 1, on_ready, on_cancel)
                end,
            })
        end
    end
    if #rows == 0 then
        self:prepare_queue_assets(operations, index + 1, on_ready, on_cancel)
        return
    end
    Modals.actions(_("Choose a build for ") .. package_title(entry.pkg, entry.id), rows, {
        cancel_callback = give_up,
    })
end

-- Runs the queue in the background: the queue page closes and a banner shows
-- progress. only, when given, picks which queued actions run.
function App:confirm_queue(only)
    if self.busy or self.state.queue_running or self:queue_count() == 0 then return end
    local entries = {}
    for _i, entry in ipairs(self.state.queue) do
        if not only or only(entry) then table.insert(entries, entry) end
    end
    if #entries == 0 then return end
    for _i, entry in ipairs(entries) do
        if action_installs_package(entry.action) then
            if NetworkMgr:willRerunWhenConnected(function() self:confirm_queue(only) end) then return end
            break
        end
    end
    local operations = {}
    for _i, entry in ipairs(entries) do
        if not entry.self_update and not entry.self_reinstall and entry.action == "uninstall" then table.insert(operations, entry) end
    end
    for _i, entry in ipairs(entries) do
        if not entry.self_update and not entry.self_reinstall and entry.action ~= "uninstall" then table.insert(operations, entry) end
    end
    for _i, entry in ipairs(entries) do
        if entry.self_update or entry.self_reinstall then table.insert(operations, entry) end
    end
    for _i, entry in ipairs(operations) do entry.auto_queued = nil end
    leave_queue_page(self)
    self.state.queue_running = true
    local batch = {
        operations = operations,
        index = 1,
        succeeded = {},
        failed = {},
        cancelled = {},
        settings_cleanup = {},
        image_installs = {},
        prompt_restart = false,
        stop_requested = false,
    }
    self.active_batch = batch
    self:prepare_queue_assets(operations, 1, function()
        self:run_next_queue_operation(batch)
    end)
    self:refresh()
end

function App:prompt_queue_confirmation()
    if self.busy or self.state.queue_running or self:queue_count() == 0 then return end
    Modals.confirm(
        _("Are you sure you want to perform all queued actions?"),
        _("Confirm"),
        function() self:confirm_queue() end
    )
end

function App:show()
    self.release_when_idle = nil
    self.stop_backend_when_idle = nil
    if not self.view then
        self.view = AppView:new{ app = self }
    end
    self:intercept_koreader_exit()
    UIManager:show(self.view)
    self.scan_plugins_on_open = true
    if self.backend_ready then
        App.schedule_android_backend_health_check(self)
        self:finish_deferred_font_uninstalls()
        self:refresh_catalog_on_open()
        self:navigate(self.state.active_tab or "home")
        self:schedule_plugin_scan_after_open()
    else
        self.t_open = socket.gettime()
        self:set_loading(_("Loading packages, please wait"))
        self:start_backend_then_reload()
    end
end

function App:refresh_catalog_on_open()
    if self.catalog_refreshing or not self.backend_ready or not self.view then return end
    if NetworkMgr:willRerunWhenConnected(function()
        self:refresh_catalog_on_open()
    end) then
        return
    end
    self.catalog_refreshing = true
    local view = self.view
    local function poll(attempt)
        if self.view ~= view then return end
        if not self.backend_ready then
            self.catalog_refreshing = false
            return
        end
        local ok, data = self.client:repo_refresh_status()
        local ready = ok and type(data) == "table" and not data.refreshing
        if ready then
            ready = self:load_packages(false, true, PACKAGE_POLL_TIMEOUT)
        end
        if not ready then
            if attempt < 300 then
                UIManager:scheduleIn(1, function() poll(attempt + 1) end)
            else
                self.catalog_refreshing = false
            end
            return
        end
        self.catalog_refreshing = false
        -- A partial refresh can update reachable repos even when another fails.
        self.state.readme_cache = {}
        self.state.release_notes_cache = {}
        self.image_files = {}
        Images.invalidate_cache(false)
        self:load_repos(true)
        self:reload_current_page()
    end
    -- The backend owns the network work; no fork or long UI-thread request.
    local ok = self.client:refresh_repos(true)
    if not ok then
        self.catalog_refreshing = false
        return
    end
    UIManager:scheduleIn(1, function() poll(1) end)
end

function App:intercept_koreader_exit()
    local menu = self.plugin and self.plugin.ui and self.plugin.ui.menu
    if not menu or type(menu.exitOrRestart) ~= "function" or self.exit_menu == menu then return end
    App.restore_koreader_exit(self)

    local original = menu.exitOrRestart
    self.exit_menu = menu
    self.exit_original = original
    self.exit_hook = function(menu_self, ...)
        -- Exiting stops the backend, which would cut a running install short.
        if install_running(self.state) then
            local args, count = { ... }, select("#", ...)
            Modals.confirm(
                _("Packages are still being installed. Exit anyway? Unfinished actions will stop."),
                _("Exit"),
                function()
                    self:restore_koreader_exit()
                    self:close()
                    original(menu_self, unpack(args, 1, count))
                end
            )
            return
        end
        self:close()
        return original(menu_self, ...)
    end
    menu.exitOrRestart = self.exit_hook
end

function App:restore_koreader_exit()
    if self.exit_menu and self.exit_menu.exitOrRestart == self.exit_hook then
        self.exit_menu.exitOrRestart = self.exit_original
    end
    self.exit_menu = nil
    self.exit_original = nil
    self.exit_hook = nil
end

-- Return true while the launcher must keep this background owner.
function App:close()
    local running = install_running(self.state)
    if not running then self:restore_koreader_exit() end
    self.catalog_refreshing = false
    if self.manual_repo_refresh then
        Modals.close_status(self.manual_repo_refresh.status)
        self.manual_repo_refresh = nil
    end
    -- Scheduled callbacks cannot be removed portably across KOReader builds.
    -- Invalidate them so reopening ZenPM can start a fresh health-check loop.
    self.backend_health_check_generation = (self.backend_health_check_generation or 0) + 1
    self.backend_health_check_scheduled = false
    if self.daemon and type(self.daemon.is_android) == "function" and self.daemon:is_android() then
        if running then
            -- Keep the backend alive until the last download finishes.
            self.stop_backend_when_idle = true
        else
            self.daemon:stop_standalone_backend()
            self.backend_ready = false
        end
    end
    if self.view then
        local view = self.view
        local dimen = view.dimen
        UIManager:close(view, "flashui", dimen)
        self.view = nil
        UIManager:nextTick(function()
            UIManager:setDirty("all", "flashui", dimen)
        end)
    end
    return running
end

function App:quit()
    self:close()
end

function App:close_book_before_update()
    local reader = require("apps/reader/readerui").instance
    if not reader then return true end

    -- Use the normal book-close path so annotations, progress and plugin data
    -- are saved while the old plugin files are still in place.
    App.restore_koreader_exit(self)
    if self.view then UIManager:close(self.view) end
    local file = reader.document.file
    -- ReaderUI's ZenPM instance quits the app when it closes. This app moves
    -- to the file manager instead, so tell the launcher to keep it.
    self.moving_to_file_manager = true
    local moved, move_err = pcall(function()
        reader:onClose()
        reader:showFileManager(file)
    end)
    self.moving_to_file_manager = nil
    if not moved then
        -- Report it like any other update that could not start, with the app
        -- back on screen: a raised error would leave it hidden and busy.
        if self.view then
            UIManager:show(self.view)
            App.intercept_koreader_exit(self)
        end
        return false, tostring(move_err)
    end
    self.plugin = require("apps/filemanager/filemanager").instance.zenpm
    if self.view then
        UIManager:show(self.view)
        App.intercept_koreader_exit(self)
    end

    -- Closing ReaderUI also closes its ZenPM instance. The backend keeps
    -- running, so this is normally just a health check.
    local ready, err = self.daemon:ensure(self.client)
    self.backend_ready = ready
    return ready, err
end

function App:restart_koreader(reopen_after_restart)
    -- Restarting stops the backend, which would cut a running install short:
    -- restart once the queue is done instead.
    if self.state and self.state.queue_running then
        self.restart_after_queue = { reopen = reopen_after_restart == true }
        Modals.info_for(_("KOReader will restart when the queue finishes."), Constants.PACKAGE_NOTICE_SECONDS)
        return
    end
    App.save_setting("reopen_after_restart", reopen_after_restart == true)
    Modals.status(_("Restarting..."))
    UIManager:forceRePaint()
    UIManager:nextTick(function()
        UIManager:nextTick(function()
            UIManager:broadcastEvent(Event:new("Restart"))
        end)
    end)
end

function App:refresh()
    if self.view then
        self.view:refresh(self._full_refresh)
    end
end

function App:set_loading(message)
    self.state.loading = message
    self.state.error = nil
    self:refresh()
end

function App:set_error(message)
    self.state.loading = nil
    self.state.error = message
    self:refresh()
end

function App:clear_status()
    self.state.loading = nil
    self.state.error = nil
end

function App:log_timing(label, since)
    local now = socket.gettime()
    local elapsed = since and (now - since) or 0
    pcall(function()
        self.client:post_log(string.format("[timing] %s: %.0fms", label, elapsed * 1000))
    end)
    return now
end

function App:schedule_plugin_scan_after_open()
    if not self.scan_plugins_on_open then return end
    UIManager:scheduleIn(0.1, function()
        if not self.view or not self.backend_ready then return end
        self:scan_plugins_after_open(1)
    end)
end

function App:scan_plugins_after_open(attempt)
    if not self.scan_plugins_on_open then return end
    if #(self.state.packages or {}) == 0 then
        local catalog_ready, packages = self:load_packages(false, true)
        if not catalog_ready or #packages == 0 then
            if attempt < Constants.MAX_POLL_RETRIES then
                UIManager:scheduleIn(Constants.POLL_DELAY_SECONDS, function()
                    if not self.view then return end
                    self:scan_plugins_after_open(attempt + 1)
                end)
            else
                self.scan_plugins_on_open = false
            end
            return
        end
        self.state.packages = packages
    end
    local ok, data = self.client:scan_installed_plugins()
    if ok then
        self.scan_plugins_on_open = false
        self.state.packages = {}
        self:reload_current_page()
        return
    end
    if (tostring(data):find("non-empty catalog", 1, true)
        or tostring(data):find("operation lock busy", 1, true))
        and attempt < Constants.MAX_POLL_RETRIES then
        UIManager:scheduleIn(Constants.POLL_DELAY_SECONDS, function()
            if not self.view then return end
            self:scan_plugins_after_open(attempt + 1)
        end)
        return
    end
    self.scan_plugins_on_open = false
    Modals.info_for(_("Plugin scan failed: ") .. tostring(data), Constants.PACKAGE_ERROR_NOTICE_SECONDS)
end

function App:schedule_android_backend_health_check()
    -- The Android companion exits after its request idle timeout. Keep it
    -- supervised while ZenPM is open so cached backend_ready state cannot
    -- outlive the service.
    if self.backend_health_check_scheduled
        or not self.view
        or not self.daemon
        or type(self.daemon.is_android) ~= "function"
        or not self.daemon:is_android() then
        return
    end

    local generation = self.backend_health_check_generation or 0
    self.backend_health_check_scheduled = true
    UIManager:scheduleIn(Constants.ANDROID_BACKEND_HEALTH_INTERVAL_SECONDS, function()
        if generation ~= (self.backend_health_check_generation or 0) then return end
        self.backend_health_check_scheduled = false
        if not self.view then return end
        if self.backend_starting then
            App.schedule_android_backend_health_check(self)
            return
        end
        if not self.backend_ready then return end

        local ok, data = self.client:health()
        if ok and self.daemon:health_matches(data) then
            App.schedule_android_backend_health_check(self)
            return
        end

        self.backend_ready = false
        self:set_loading(_("Loading packages, please wait"))
        self:start_backend_then_reload()
    end)
end

function App:backend_started(data, on_ready)
    self.backend_starting = false
    self.backend_ready = true
    self.version = data and data.version or self.version or "?"
    App.schedule_android_backend_health_check(self)
    if self.t_open then
        self:log_timing("backend ready (open -> health ok)", self.t_open)
    end
    self:clear_status()
    self:refresh_catalog_on_open()
    self:finish_deferred_font_uninstalls()
    if on_ready then
        on_ready()
    else
        self:refresh()
    end
    self:schedule_plugin_scan_after_open()
end

function App:backend_failed(message)
    self.backend_starting = false
    self.backend_ready = false
    self:set_error(message)
    Modals.info(message)
end

function App:poll_backend_ready(attempt, on_ready)
    local delay = attempt <= 1
        and Constants.CONNECT_INITIAL_DELAY_SECONDS
        or Constants.CONNECT_RETRY_DELAY_SECONDS
    UIManager:scheduleIn(delay, function()
        local ok, data = self.client:health()
        if ok and self.daemon:health_matches(data) then
            self:backend_started(data, on_ready)
            return
        end
        if attempt >= Constants.CONNECT_RETRIES then
            self:backend_failed(_(Constants.DAEMON_UNAVAILABLE_MESSAGE))
            return
        end
        self:poll_backend_ready(attempt + 1, on_ready)
    end)
end

function App:start_backend_then_reload()
    if self.backend_starting then
        return
    end
    self.backend_starting = true
    UIManager:scheduleIn(0.1, function()
        local changed, prepare_err = self.daemon:ensure_backend_files()
        if prepare_err then
            self:backend_failed(prepare_err)
            return
        end

        local healthy, health_data = self.client:health()
        if healthy and not changed and self.daemon:health_matches(health_data) then
            self:backend_started(health_data, function()
                self:reload_current_page()
            end)
            return
        elseif healthy then
            self.daemon:stop_known_backends()
            changed = true
        end

        self:set_loading(_("Loading packages, please wait"))
        local started, err = self.daemon:start(true)
        if not started then
            self:backend_failed(err)
            return
        end
        self:poll_backend_ready(1, function()
            self:reload_current_page()
        end)
    end)
end

function App:ensure_backend()
    if self.backend_starting then
        self:set_loading(_("Loading packages, please wait"))
        return false
    end

    -- Backend already verified healthy this session: skip the per-navigate
    -- ensure_backend_files() (shells out to uname) + synchronous /health.
    -- A daemon restart or /repo/refresh clears backend_ready to force re-check.
    if self.backend_ready then
        return true
    end

    local changed, prepare_err = self.daemon:ensure_backend_files()
    if prepare_err then
        self:set_error(prepare_err)
        Modals.info(prepare_err)
        self.backend_ready = false
        return false
    end

    local healthy, health_data = self.client:health()
    if healthy and not changed and self.daemon:health_matches(health_data) then
        self.backend_ready = true
        self.version = health_data and health_data.version or self.version or "?"
        return true
    elseif healthy then
        self.daemon:stop_known_backends()
        changed = true
    end

    self:set_loading(_("Loading packages, please wait"))
    -- Do not use Daemon:ensure here: it retries with socket.sleep() on the
    -- UI thread. Startup is scheduled by start_backend_then_reload() so touch
    -- input remains responsive while the companion comes up.
    self:start_backend_then_reload()
    return false
end

function App:platform()
    return self.daemon:platform_filter()
end

function App:package_platforms()
    if self.daemon:detect_platform() == "kindle"
            and self.state.show_kindle_scriptlets ~= true then
        return "koreader"
    end
    return self.daemon:package_platform_filter()
end

function App:image_file_for(value)
    value = tostring(value or "")
    if value == "" then
        return nil
    end
    if self.image_files[value] and Util.path_exists(self.image_files[value]) then
        return self.image_files[value]
    end
    local file = Images.file_for(self.client, self:platform(), value)
    if file then
        self.image_files[value] = file
    end
    return file
end

function App:cached_image_file(value)
    value = tostring(value or "")
    if value == "" then
        return nil, false
    end
    if self.image_files[value] and Util.path_exists(self.image_files[value]) then
        return self.image_files[value], false
    end
    local file = Images.cached_file(self:platform(), value)
    if file then
        self.image_files[value] = file
        return file, false
    end
    return nil, Images.is_failed(value)
end

function App:load_next_readme_image()
    if not self.state.show_readme_images then
        self.readme_image_queue = {}
        self.readme_image_pending = {}
        self.readme_image_loading = false
        return
    end
    local value = table.remove(self.readme_image_queue, 1)
    if not value then
        self.readme_image_loading = false
        return
    end
    self:image_file_for(value)
    self.readme_image_pending[value] = nil
    if #self.readme_image_queue == 0 then
        self.readme_image_loading = false
        self:refresh()
        return
    end
    UIManager:scheduleIn(0.05, function()
        self:load_next_readme_image()
    end)
end

function App:queue_readme_image(value)
    value = tostring(value or "")
    if not self.state.show_readme_images or value == "" or self.readme_image_pending[value] or Images.is_failed(value) then
        return
    end
    if self:cached_image_file(value) then
        return
    end
    self.readme_image_pending[value] = true
    table.insert(self.readme_image_queue, value)
    if self.readme_image_loading then
        return
    end
    self.readme_image_loading = true
    UIManager:nextTick(function()
        self:load_next_readme_image()
    end)
end

function App:load_next_package_image()
    local value = table.remove(self.package_image_queue, 1)
    if not value then
        self.package_image_loading = false
        return
    end
    local file = self:image_file_for(value)
    if not file and not Images.is_failed(value) and self.package_image_pending[value] then
        table.insert(self.package_image_queue, value)
    else
        self.package_image_pending[value] = nil
    end
    if #self.package_image_queue == 0 then
        self.package_image_loading = false
        self:refresh()
        return
    end
    UIManager:scheduleIn(0.05, function()
        self:load_next_package_image()
    end)
end

function App:begin_package_image_render()
    self.package_image_queue = {}
    self.package_image_pending = {}
end

function App:queue_package_image(value)
    value = tostring(value or "")
    if value == "" or self.package_image_pending[value] or Images.is_failed(value) then return end
    if self:cached_image_file(value) then return end
    self.package_image_pending[value] = true
    table.insert(self.package_image_queue, value)
    if self.package_image_loading then return end
    self.package_image_loading = true
    UIManager:nextTick(function()
        self:load_next_package_image()
    end)
end

function App:package_icon_file(pkg)
    if is_zenpm_package(pkg) then
        local icon = Images.asset("zenpm.svg")
        return icon, true, icon, "zenpm"
    end
    local icon_value, is_category_icon = Images.package_icon(pkg)
    local fallback_value = Images.package_fallback(pkg)
    local source = icon_value == fallback_value and "repo-fallback" or "package"
    if Models.is_image_asset_package(pkg) then
        if self.state.show_readme_images == false then
            fallback_value = Images.category_icon(pkg.category) or Images.asset("packages.svg")
            return fallback_value, true, fallback_value, "fallback"
        end
        local file = self:cached_image_file(icon_value)
        if file then return file, false, icon_value, source end
        self:queue_package_image(icon_value)
        fallback_value = Images.category_icon(pkg.category) or Images.asset("packages.svg")
        return fallback_value, true, fallback_value, "fallback"
    end
    local file = self:image_file_for(icon_value)
    if file then
        return file, is_category_icon or icon_value == fallback_value or tostring(file):lower():match("%.svg$") ~= nil, icon_value, source
    end
    return self:image_file_for(fallback_value), true, fallback_value, "fallback"
end

function App:package_featured_file(pkg)
    if Models.is_image_asset_package(pkg) and self.state.show_readme_images == false then
        return self:package_icon_file(pkg)
    end
    return self:image_file_for(Images.featured_image(pkg)) or self:package_icon_file(pkg)
end

function App:repo_icon_file(repo)
    return self:image_file_for(Images.repo_icon(repo)) or self:image_file_for(Images.asset("sources.svg"))
end

function App:scroll_key()
    if self.state.page == "readerbackdrop_groups" then
        return "readerbackdrop:" .. self.state.readerbackdrop.groups.kind
    end
    if self.state.page == "installed" and self.state.installed_folder then
        return "installed:" .. self.state.installed_folder
    end
    if self.state.page == "source_details" and self.state.current_repo then
        return "source:" .. tostring(self.state.current_repo.name)
    end
    if self.state.page == "category_details" and self.state.current_category then
        return "category:" .. tostring(self.state.current_category.id)
    end
    if self.state.page == "package_details" and self.state.current_package then
        return "package:" .. tostring(self.state.current_package.id or self.state.current_package.name) .. ":" .. tostring(self.state.details_tab or "readme")
    end
    return self.state.page
end

function App:reset_scroll(key)
    self.state.scroll[key or self:scroll_key()] = 0
end

function App:navigate(tab_id, full_refresh)
    self._full_refresh = full_refresh ~= false
    if tab_id == "home" then
        self:show_featured()
    elseif tab_id == "categories" then
        self:show_categories()
    elseif tab_id == "sources" then
        self:show_sources()
    elseif tab_id == "installed" then
        self.state.installed_folder = nil
        self:show_installed()
    elseif tab_id == "debug" then
        self:show_debug()
    else
        self:show_search()
    end
    self._full_refresh = nil
end

function App:reload_current_page()
    if self.state.page == "readerbackdrop_groups" then
        -- A catalog refresh drops the loaded tags and collections.
        if self.state.readerbackdrop.groups then
            self:show_readerbackdrop_group_list()
        else
            self:show_category_details("screensavers")
        end
    elseif self.state.page == "package_details" and self.state.current_package then
        self:show_package_details(self.state.current_package.id or self.state.current_package.name, self.state.details_from, true, self.state.details_tab, self.state.current_package.patch_asset or self.state.current_package.icon_pack_asset)
    elseif self.state.page == "installed" and self.state.installed_folder then
        self:show_installed()
    elseif self.state.page == "category_details" and self.state.current_category then
        self:show_category_details(self.state.current_category.id)
    elseif self.state.page == "source_details" and self.state.current_repo then
        self:show_source_details(self.state.current_repo.name)
    else
        self:navigate(self.state.active_tab or "home", false)
    end
end

local function normalized_version(value)
    value = tostring(value or "")
    value = value:gsub("^%s+", ""):gsub("%s+$", "")
    value = value:gsub("^refs/tags/", "")
    value = value:gsub("^[vV]", "")
    return value
end

local function version_gt(a, b)
    a = normalized_version(a)
    b = normalized_version(b)
    local function parts(value)
        local base, prerelease = value:match("^([%d%.]+)%-(.+)$")
        if not base then base = value end
        local out = {}
        for n in base:gmatch("%d+") do
            table.insert(out, tonumber(n) or 0)
        end
        local label = prerelease and prerelease:lower():match("^([%a]+)") or nil
        local number = prerelease and tonumber(prerelease:match("(%d+)$")) or 0
        return out, label, number
    end
    local ap, a_label, a_number = parts(a)
    local bp, b_label, b_number = parts(b)
    local max = math.max(#ap, #bp)
    for i = 1, max do
        local av, bv = ap[i] or 0, bp[i] or 0
        if av > bv then return true end
        if av < bv then return false end
    end
    if a_label ~= b_label then
        if not a_label or not b_label then return a_label == nil end
        return a_label > b_label
    end
    if a_label then return a_number > b_number end
    if max > 0 then return false end
    return a > b
end

local function platform_capabilities(value)
    local list, set = {}, {}
    for part in tostring(value or ""):gmatch("[^,]+") do
        local normalized = Util.trim(part):lower()
        if normalized ~= "" and not set[normalized] then
            set[normalized] = true
            table.insert(list, normalized)
        end
    end
    return list, set
end

local function package_matches_platforms(pkg, platforms)
    if type(pkg) ~= "table" or type(pkg.platforms) ~= "table" then
        return false
    end
    local required = 0
    for _i, platform in ipairs(pkg.platforms) do
        local normalized = Util.trim(tostring(platform or "")):lower()
        if normalized ~= "" then
            required = required + 1
            if not platforms[normalized] then
                return false
            end
        end
    end
    for _i, platform in ipairs(type(pkg.incompatible_platforms) == "table" and pkg.incompatible_platforms or {}) do
        local normalized = Util.trim(tostring(platform or "")):lower()
        if normalized ~= "" and platforms[normalized] then
            return false
        end
    end
    return required > 0
end

local function merge_compatible_packages(out, seen, packages, platforms)
    for _i, pkg in ipairs(packages or {}) do
        local id = tostring(pkg.id or pkg.name or "")
        if id ~= "" and not seen[id] and package_matches_platforms(pkg, platforms) then
            seen[id] = true
            table.insert(out, pkg)
        end
    end
end

-- Serve the package catalog from an in-memory session cache. The Go daemon's
-- catalog already carries every field the UI needs, so once loaded we reuse it
-- across tab/filter/sort/detail navigation with no further /packages calls.
-- force=true (install/uninstall/refresh) or check_updates bypass the cache.
function App:load_packages(check_updates, force, timeout)
    if not force and not check_updates and self.state.packages and #self.state.packages > 0 then
        return true, self.state.packages
    end
    if not self.state.filter_installable then
        local ok, data = self.client:list_packages(nil, check_updates, self.state.beta_updates, self.state.alpha_updates, timeout)
        if not ok then
            return false, {}, data
        end
        local packages = Models.filter_kindle_scriptlets(
            type(data) == "table" and data or {}, self.state.show_kindle_scriptlets)
        self.state.packages = packages
        return true, packages
    end
    local filter = self:package_platforms()
    local capabilities, capability_set = platform_capabilities(filter)
    local ok, data = self.client:list_packages(filter, check_updates, self.state.beta_updates, self.state.alpha_updates, timeout)
    if not ok then
        return false, {}, data
    end
    local packages = {}
    local seen = {}
    merge_compatible_packages(packages, seen, type(data) == "table" and data or {}, capability_set)
    if #packages > 0 or #capabilities <= 1 then
        packages = Models.filter_kindle_scriptlets(packages, self.state.show_kindle_scriptlets)
        self.state.packages = packages
        return true, packages
    end
    for _i, platform in ipairs(capabilities) do
        ok, data = self.client:list_packages(platform, check_updates, self.state.beta_updates, self.state.alpha_updates, timeout)
        if not ok then
            return false, {}, data
        end
        merge_compatible_packages(packages, seen, type(data) == "table" and data or {}, capability_set)
    end
    packages = Models.filter_kindle_scriptlets(packages, self.state.show_kindle_scriptlets)
    self.state.packages = packages
    return true, packages
end

function App:load_repos(force)
    if not force and self.state.repos and #self.state.repos > 0 then
        return true, self.state.repos
    end
    local ok, data = self.client:list_repos()
    if not ok then
        return false, {}, data
    end
    local repos = type(data) == "table" and data or {}
    self.state.repos = repos
    return true, repos
end

function App:has_readerbackdrop()
    local state = self.state.readerbackdrop or {}
    self.state.readerbackdrop = state
    if state.enabled then return true end
    -- Installed images outlive the source, so only a configured source counts.
    local _ok, repos = self:load_repos()
    for _i, repo in ipairs(repos or {}) do
        if repo.name == Constants.REPO_READERBACKDROP_NAME then
            state.enabled = true
            return true
        end
    end
    return false
end

function App:has_image_source(category_id)
    if self:has_readerbackdrop() then return true end
    local category = Models.category_for_id(category_id)
    for _i, pkg in ipairs(self.state.packages or {}) do
        if pkg.repo ~= Constants.REPO_READERBACKDROP_NAME and Models.package_in_category(pkg, category) then
            return true
        end
    end
    return false
end

function App:open_category(category_id)
    if Models.image_category_unavailable(category_id) then
        Modals.info(category_id == "wallpapers" and _("Wallpapers are temporarily unavailable.")
            or _("Screensavers are temporarily unavailable."))
        return
    end
    if (category_id == "screensavers" or category_id == "wallpapers")
            and not self:has_image_source(category_id) then
        self:prompt_image_source(category_id)
        return
    end
    self:show_category_details(category_id)
end

function App:prompt_image_source(category_id)
    Modals.actions(category_id == "wallpapers" and _("Add a source to browse wallpapers.")
            or _("Add a source to browse screensavers."), {
        {
            text = _("Add ReaderBackdrop"),
            callback = function() self:add_readerbackdrop(category_id) end,
        },
        {
            text = _("Add custom repository"),
            callback = function()
                self:prompt_add_source(function()
                    -- A new source lists no packages until the catalog is refreshed.
                    self:refresh_repos(function()
                        if self:has_image_source(category_id) then
                            self:show_category_details(category_id)
                        end
                    end)
                end)
            end,
        },
    })
end

function App:add_readerbackdrop(category_id)
    Modals.status(_("Adding ReaderBackdrop..."))
    UIManager:forceRePaint()
    local ok, err = self.client:add_repo(
        Constants.REPO_READERBACKDROP_NAME, Constants.REPO_READERBACKDROP_URL)
    Modals.close_status()
    if not ok then
        Modals.info(_("Could not add source: ") .. tostring(err))
        return
    end
    self.state.repos = {}
    self:show_category_details(category_id)
end

local function readerbackdrop_tag(state)
    local category = state.page == "category_details" and state.current_category or {}
    if category.id == "wallpapers" then return "zen-wallpaper" end
    if category.id == "screensavers" then return (state.readerbackdrop or {}).tag or "" end
    return ""
end

local function readerbackdrop_collection(state)
    if state.page == "category_details" then return (state.readerbackdrop or {}).collection or "" end
    return ""
end

local function readerbackdrop_sort(state)
    -- The API cannot sort a collection's images: they are sorted once loaded.
    if readerbackdrop_collection(state) ~= "" then return "downloads" end
    local sort = (state.sorts or {})[state.page == "source_details" and "source" or "category"]
    return sort == "published_at_desc" and "createdAt" or sort == "published_at_asc" and "oldest" or "downloads"
end

local function readerbackdrop_loaded(state, query)
    local loaded = state.readerbackdrop or {}
    return (readerbackdrop_collection(state) ~= "" or loaded.query == query)
        and loaded.loaded_tag == readerbackdrop_tag(state)
        and (loaded.loaded_collection or "") == readerbackdrop_collection(state)
        and (loaded.loaded_sort or "downloads") == readerbackdrop_sort(state)
end

local function readerbackdrop_packages(packages, state)
    local ids = (state.readerbackdrop or {}).package_ids
    if not ids then return packages end
    local collection = readerbackdrop_collection(state)
    local out = {}
    for _i, pkg in ipairs(packages or {}) do
        if ids[pkg.id] or collection == "" and pkg.repo ~= Constants.REPO_READERBACKDROP_NAME then
            table.insert(out, pkg)
        end
    end
    return out
end

function App:readerbackdrop_query()
    if self.state.page == "category_details" and self.state.current_category
            and (self.state.current_category.id == "screensavers"
                or self.state.current_category.id == "wallpapers") then
        return self.state.filters.category or ""
    end
    if self.state.page == "source_details" and self.state.current_repo
            and self.state.current_repo.name == Constants.REPO_READERBACKDROP_NAME then
        return self.state.filters.source or ""
    end
end

function App:set_readerbackdrop_category(value)
    local previous_page = self.state.page
    self.state.page = "category_details"
    local state = self.state.readerbackdrop
    state.tag = value or ""
    state.collection, state.collection_name = "", nil
    self:reset_scroll("category:screensavers")
    if self:load_readerbackdrop_page(1, self:readerbackdrop_query() or "") then
        self:show_category_details("screensavers")
    else
        self.state.page = previous_page
    end
end

function App:set_readerbackdrop_collection(collection)
    local previous_page = self.state.page
    self.state.page = "category_details"
    local state = self.state.readerbackdrop
    state.collection = collection and collection.id or ""
    state.collection_name = collection and collection.name or nil
    state.tag = ""
    self.state.filters.category = ""
    self:reset_scroll(self:scroll_key())
    if self:load_readerbackdrop_page(1, "") then
        self:show_category_details(self.state.current_category.id)
    else
        self.state.page = previous_page
    end
end

-- The API lists tags and collections a page at a time and searches them itself.
function App:show_readerbackdrop_groups(kind, page, query)
    page = page or 1
    query = Util.trim(query)
    local groups = self.state.readerbackdrop.groups
    if page > 1 and (not groups or groups.kind ~= kind or page > groups.total_pages) then return false end
    Modals.status(kind == "tags" and _("Loading tags...") or _("Loading collections..."))
    UIManager:forceRePaint()
    local ok, data
    if kind == "tags" then
        ok, data = self.client:readerbackdrop_tags(page, query,
            (self.state.sorts or {}).readerbackdrop == "name_asc" and "name" or "popular")
    else
        ok, data = self.client:readerbackdrop_collections(page, query,
            (self.state.sorts or {}).readerbackdrop_collections or "likes")
    end
    Modals.close_status()
    if not ok then
        Modals.info_for((kind == "tags" and _("Could not load tags: ") or _("Could not load collections: "))
            .. tostring(data), Constants.PACKAGE_ERROR_NOTICE_SECONDS)
        return false
    end
    data = type(data) == "table" and data or {}
    local items = page > 1 and groups.items or {}
    if page == 1 and query == "" then
        table.insert(items, { id = "", name = _("All"), readerbackdrop_group = kind })
    end
    local seen = {}
    for _i, item in ipairs(items) do seen[item.id] = true end
    local source = kind == "tags" and data.tags or data.collections
    for _i, item in ipairs(type(source) == "table" and source or {}) do
        local id = kind == "tags" and item.name or item.id
        if type(item.name) == "string" and item.name ~= "" and type(id) == "string" and id ~= ""
                and not seen[id] and (kind ~= "tags" or Util.trim(item.name):lower() ~= "zen-wallpaper") then
            seen[id] = true
            table.insert(items, { id = id, name = item.name, count = item.imageCount, readerbackdrop_group = kind })
        end
    end
    self.state.readerbackdrop.groups = { kind = kind, items = items, page = page,
        total_pages = tonumber(data.total_pages) or 1 }
    self.state.filters.readerbackdrop = query
    if page == 1 then self:reset_scroll("readerbackdrop:" .. kind) end
    self:show_readerbackdrop_group_list()
    return true
end

function App:show_readerbackdrop_group_list()
    local groups = self.state.readerbackdrop.groups
    self.state.page = "readerbackdrop_groups"
    local visible = {}
    for _i, item in ipairs(groups.items) do table.insert(visible, item) end
    if groups.page < groups.total_pages then
        table.insert(visible, {
            name = groups.kind == "tags" and _("Load more tags") or _("Load more collections"),
            readerbackdrop_load_more = true,
        })
    end
    self.state.visible_packages = visible
    self:clear_status()
    self:refresh()
end

function App:load_readerbackdrop_page(page, query)
    if not self:has_readerbackdrop() then return false end
    query = Util.trim(query)
    local state = self.state.readerbackdrop
    local tag = readerbackdrop_tag(self.state)
    local collection = readerbackdrop_collection(self.state)
    local sort_by = readerbackdrop_sort(self.state)
    if state.loading or (page > 1 and readerbackdrop_loaded(self.state, query)
            and state.total_pages and page > state.total_pages) then
        return false
    end
    state.loading = true
    local wallpapers = tag == "zen-wallpaper"
    local search = collection == "" and query or ""
    Modals.status(page == 1 and (search ~= "" and _("Searching ReaderBackdrop...")
        or wallpapers and _("Loading wallpapers...") or _("Loading screensavers..."))
        or wallpapers and _("Loading more wallpapers...") or _("Loading more screensavers..."))
    UIManager:forceRePaint()
    local ok, data = self.client:load_readerbackdrop(page, search, tag, sort_by, collection)
    Modals.close_status()
    state.loading = false
    if not ok then
        Modals.info_for(_("Could not load ReaderBackdrop: ") .. tostring(data), Constants.PACKAGE_ERROR_NOTICE_SECONDS)
        return false
    end
    local loaded, packages, err = self:load_packages(false, true)
    if not loaded then
        Modals.info_for(_("Could not load packages: ") .. tostring(err), Constants.PACKAGE_ERROR_NOTICE_SECONDS)
        return false
    end
    data = type(data) == "table" and data or {}
    state.page = tonumber(data.page) or page
    local total_pages = tonumber(data.total_pages)
    local total = tonumber(data.total)
    state.total_pages = total_pages and total_pages > 0 and total_pages or nil
    state.total = total and total >= 0 and total or nil
    state.query = query
    state.loaded_tag = tag
    state.loaded_sort = sort_by
    state.loaded_collection = collection
    if type(data.package_ids) == "table" then
        state.package_ids = page == 1 and {} or state.package_ids or {}
        for _i, id in ipairs(data.package_ids) do state.package_ids[id] = true end
    else
        state.package_ids = nil
    end
    if query == "" and collection == "" and state.total then
        if tag == "" then
            state.site_total = state.total
        elseif tag == "zen-wallpaper" then
            state.wallpaper_total = state.total
        end
    end
    self.state.packages = packages
    return true
end

function App:load_more_readerbackdrop()
    if self.state.page == "readerbackdrop_groups" then
        local groups = self.state.readerbackdrop.groups
        return self:show_readerbackdrop_groups(groups.kind, groups.page + 1, self.state.filters.readerbackdrop)
    end
    local query = self:readerbackdrop_query()
    if query == nil or not self:has_readerbackdrop() then return false end
    local state = self.state.readerbackdrop
    local page = readerbackdrop_loaded(self.state, query)
        and (tonumber(state.page) or 1) + 1 or 1
    if not self:load_readerbackdrop_page(page, query) then return false end
    self:reload_current_page()
    return true
end

function App:show_featured()
    self.state.page = "home"
    self.state.active_tab = "home"
    if not self:ensure_backend() then return end
    self:set_loading(_("Loading featured packages..."))
    local t_load = socket.gettime()
    local ok, packages, err = self:load_packages()
    if not ok then
        self:set_error(_("Failed to load packages: ") .. tostring(err))
        return
    end
    self:log_timing("load_packages (catalog read)", t_load)
    self.state.packages = packages
    self.state.featured_packages = Models.select_featured(packages)
    self:clear_status()
    self:refresh()
    if self.t_open then
        self:log_timing("home rendered from cache (open -> paint)", self.t_open)
        self.t_open = nil
    end

    -- First run: catalog cache was empty and the backend is refreshing repos in
    -- the background. Poll until the DB results appear, then re-render.
    if #packages == 0 then
        UIManager:scheduleIn(0.05, function()
            if self.state.page ~= "home" then return end
            self:reload_featured_until_ready(1)
        end)
    end
end

-- Poll the catalog after a first-run background refresh until packages appear.
function App:reload_featured_until_ready(attempt)
    if not self.view or self.state.page ~= "home" then return end
    local ok, packages = self:load_packages(false, false, PACKAGE_POLL_TIMEOUT)
    if ok and #packages > 0 then
        self.state.packages = packages
        self.state.featured_packages = Models.select_featured(packages)
        self:refresh()
        if self.t_open then
            self:log_timing("home populated after refresh (open -> packages)", self.t_open)
            self.t_open = nil
        end
        return
    end
    if attempt >= Constants.MAX_POLL_RETRIES then return end
    UIManager:scheduleIn(Constants.POLL_DELAY_SECONDS, function()
        self:reload_featured_until_ready(attempt + 1)
    end)
end

function App:show_search()
    self.state.page = "search"
    self.state.active_tab = "search"
    if not self:ensure_backend() then return end
    self:set_loading(_("Loading packages..."))
    local ok, packages, err = self:load_packages()
    if not ok then
        self:set_error(_("Failed to load packages: ") .. tostring(err))
        return
    end
    self.state.packages = packages
    local discover_packages = {}
    for _i, pkg in ipairs(packages) do
        if not Models.is_image_asset_package(pkg) then
            table.insert(discover_packages, pkg)
        end
    end
    self.state.discover_packages = discover_packages
    self.state.visible_packages = self:sorted_packages("search", Models.filter_packages(discover_packages, self.state.filters.search))
    self:clear_status()
    self:refresh()
end

function App:show_categories()
    self.state.page = "categories"
    self.state.active_tab = "categories"
    if not self:ensure_backend() then return end
    self:set_loading(_("Loading categories..."))
    local ok, packages, err = self:load_packages()
    if not ok then
        self:set_error(_("Failed to load packages: ") .. tostring(err))
        return
    end
    self.state.packages = packages
    local categories = Models.category_cards(packages, self.state.show_kindle_scriptlets)
    if self:has_readerbackdrop() then
        for _i, category in ipairs(categories) do
            if category.id == "screensavers" then
                category.count_label = tostring(self.state.readerbackdrop.site_total or 2085)
            elseif category.id == "wallpapers" then
                category.count_label = tostring(self.state.readerbackdrop.wallpaper_total or 10)
            end
        end
    end
    self.state.categories = categories
    self.state.visible_categories = Models.filter_categories(categories, self.state.filters.categories)
    self.state.current_category = nil
    self:clear_status()
    self:refresh()
end

function App:show_category_details(category_id)
    self.state.page = "category_details"
    self.state.active_tab = "categories"
    if not self:ensure_backend() then return end
    self:set_loading(_("Loading category..."))
    local category = Models.category_for_id(category_id, self.state.show_kindle_scriptlets)
    if not category then
        self:set_error(_("Category not found."))
        return
    end
    local ok, packages, err = self:load_packages()
    if not ok then
        self:set_error(_("Failed to load packages: ") .. tostring(err))
        return
    end
    self.state.packages = packages
    self.state.current_category = category
    if (category.id == "screensavers" or category.id == "wallpapers") and self:has_readerbackdrop() then
        local readerbackdrop = self.state.readerbackdrop
        if category.id == "wallpapers" then
            readerbackdrop.collection, readerbackdrop.collection_name = "", nil
        end
        local query = self.state.filters.category or ""
        if readerbackdrop.total == nil or not readerbackdrop_loaded(self.state, query) then
            if self:load_readerbackdrop_page(1, query) then
                packages = self.state.packages
            end
        end
    end
    local category_packages = Models.packages_in_category(packages, category)
    if category.id == "screensavers" or category.id == "wallpapers" then
        category_packages = readerbackdrop_packages(category_packages, self.state)
    end
    if category.id == "screensavers" then
        category_packages = Models.filter_packages_by_tag(
            category_packages, (self.state.readerbackdrop or {}).tag)
    end
    self.state.packages = packages
    self.state.category_packages = category_packages
    self.state.visible_packages = self:sorted_packages("category", Models.filter_packages(category_packages, self.state.filters.category))
    self:clear_status()
    self:refresh()
end

function App:show_installed(folder_id)
    if folder_id then self.state.installed_folder = folder_id end
    self.state.page = "installed"
    self.state.active_tab = "installed"
    if not self:ensure_backend() then return end
    self:set_loading(_("Loading installed packages..."))
    local ok, packages, err = self:load_packages()
    if not ok then
        self:set_error(_("Failed to load packages: ") .. tostring(err))
        return
    end
    local installed = Models.installed_packages(packages)
    self.state.packages = packages
    self.state.installed_packages = installed
    local visible = Models.visible_installed_packages(
        installed, self.state.filters.installed, self.state.installed_folder, self.state.show_kindle_scriptlets)
    self.state.visible_packages = self:sorted_packages(
        self.state.installed_folder and "installed_images" or "installed", visible)
    self:clear_status()
    self:refresh()
end

function App:show_sources()
    self.state.page = "sources"
    self.state.active_tab = "sources"
    if not self:ensure_backend() then return end
    self:set_loading(_("Loading sources..."))
    local ok, repos, err = self:load_repos()
    if not ok then
        self:set_error(_("Failed to load sources: ") .. tostring(err))
        return
    end
    self.state.repos = self:sorted_repos(repos)
    self.state.current_repo = nil
    self:clear_status()
    self:refresh()
end

function App:show_source_details(name)
    self.state.page = "source_details"
    self.state.active_tab = "sources"
    if not self:ensure_backend() then return end
    self:set_loading(_("Loading source..."))
    local ok_repos, repos, repo_err = self:load_repos()
    if not ok_repos then
        self:set_error(_("Failed to load source: ") .. tostring(repo_err))
        return
    end
    local repo = Util.table_find(repos, function(r) return r.name == name end)
    if not repo then
        self:set_error(_("Source not found."))
        return
    end
    local ok_pkgs, packages, pkg_err = self:load_packages()
    if not ok_pkgs then
        self:set_error(_("Failed to load packages: ") .. tostring(pkg_err))
        return
    end
    self.state.repos = repos
    self.state.packages = packages
    self.state.current_repo = repo
    if repo.name == Constants.REPO_READERBACKDROP_NAME then
        local readerbackdrop = self.state.readerbackdrop
        local query = self.state.filters.source or ""
        if readerbackdrop.total == nil or not readerbackdrop_loaded(self.state, query) then
            if self:load_readerbackdrop_page(1, query) then
                packages = self.state.packages
            end
        end
    end
    local visible = {}
    for _i, pkg in ipairs(packages) do
        if pkg.repo == repo.name then
            table.insert(visible, pkg)
        end
    end
    if repo.name == Constants.REPO_READERBACKDROP_NAME then
        visible = readerbackdrop_packages(visible, self.state)
    end
    self.state.packages = packages
    self.state.visible_packages = self:sorted_packages("source", Models.filter_packages(visible, self.state.filters.source))
    self:clear_status()
    self:refresh()
end

function App:show_package_details(requested_id, from_tab, force_reload, details_tab, package_asset)
    if self.state.page ~= "package_details" then
        self.state.details_origin = {
            page = self.state.page,
            tab = self.state.active_tab,
            repo = self.state.current_repo,
            category = self.state.current_category,
            installed_folder = self.state.installed_folder,
        }
    end
    self.state.page = "package_details"
    self.state.active_tab = from_tab or self.state.active_tab or "search"
    self.state.details_from = from_tab or self.state.active_tab or "search"
    if not self:ensure_backend() then return end
    -- The catalog lookup is cached; direct GitHub mode checks releases below.
    local ok, packages, err = self:load_packages(false, force_reload)
    if not ok then
        self:set_error(_("Failed to load package: ") .. tostring(err))
        return
    end
    local pkg = Models.find_package(packages, requested_id)
    if not pkg then
        self:set_error(_("Package not found."))
        return
    end
    if self.state.direct_github and package_supports_direct_github(pkg) then
        local github_releases = pkg.github_releases
        if type(github_releases) ~= "table" then
            local release_ok, release_data = self.client:get_package_releases(pkg.id or pkg.name, true)
            if release_ok and type(release_data) == "table" and type(release_data.releases) == "table" then
                github_releases = release_data.releases
                pkg.github_releases = github_releases
            end
        end
        if type(github_releases) == "table" then
            local latest
            local allow_alpha = self.state.alpha_updates and package_id(pkg) == "zen-ui"
            for _i, release in ipairs(github_releases) do
                local tag = tostring(release.tag_name or "")
                local alpha = tag:lower():find("-alpha", 1, true) ~= nil
                if tag ~= "" and ((alpha and allow_alpha)
                    or (not alpha and (not release.prerelease or (self.state.beta_updates and not allow_alpha))))
                    and (not latest or version_gt(tag, latest)) then
                    latest = tag
                end
            end
            if latest then
                pkg.github_latest_version = latest
                pkg.version = latest
                local installed = pkg.installed_version
                pkg.update_available = pkg.installed and installed and normalized_version(installed) ~= "0.0.0"
                    and version_gt(latest, installed) or false
                pkg.latest_version = latest
                pkg.latest_release = pkg.update_available and latest or nil
            end
        end
    end
    -- For an installed patch item, show the patch itself (not its parent package):
    -- rebuild the single-asset item so the title, card and modify menu act on the patch.
    if type(package_asset) == "string" and package_asset ~= "" then
        if Models.is_patch_package(pkg) then
            pkg = Models.installed_patch_item(pkg, package_asset)
        elseif Models.is_icon_pack_package(pkg) then
            pkg = Models.installed_icon_pack_item(pkg, package_asset)
        end
    end
    self.state.packages = packages
    local cache_key = tostring(pkg.id or pkg.name or "")
    if Models.has_readme(pkg) and cache_key ~= "" then
        local cached = self.state.readme_cache[cache_key]
        if cached == nil then
            local readme_ok, data, status_code = self.client:get_package_readme(cache_key)
            if readme_ok and type(data) == "table" and type(data.readme) == "string" then
                cached = {
                    readme = data.readme,
                    base_url = data.readme_base_url,
                    image_base_url = data.readme_image_base_url,
                    image_refs = data.readme_image_refs,
                }
                self.state.readme_cache[cache_key] = cached
            elseif not readme_ok then
                local error_code = content_load_error_code(status_code, data)
                log_content_load_error("README", cache_key, data, error_code)
                -- Not cached: the next visit tries again, e.g. once Wi-Fi is back.
                cached = { error_code = error_code, error = tostring(data or "") }
            else
                cached = {}
            end
        end
        if type(cached) == "table" then
            pkg.readme = cached.readme
            pkg.readme_base_url = cached.base_url
            pkg.readme_image_base_url = cached.image_base_url
            pkg.readme_image_refs = cached.image_refs
            pkg.readme_error_code = cached.error_code
            pkg.readme_error = cached.error
        end
    end
    local selected_tab = "readme"
    if details_tab == "release_notes" and Models.has_release_notes(pkg, self.state.beta_updates or self.state.alpha_updates) then
        selected_tab = "release_notes"
        self:load_package_release_notes(pkg)
    elseif details_tab and details_tab == Models.asset_details_tab(pkg) and #Models.package_assets(pkg) > 0 then
        selected_tab = details_tab
    end
    self.state.current_package = pkg
    self.state.details_tab = selected_tab
    self.state.details_featured_expanded = false
    self:reset_scroll("package:" .. cache_key .. ":" .. self.state.details_tab)
    self:clear_status()
    self:refresh()
end

function App:set_package_details_tab(tab)
    local pkg = self.state.current_package or {}
    if tab == "release_notes" and Models.has_release_notes(pkg, self.state.beta_updates or self.state.alpha_updates) then
        self:load_package_release_notes(pkg)
    elseif tab and tab == Models.asset_details_tab(pkg) and #Models.package_assets(pkg) > 0 then
        -- Keep the requested asset tab.
    else
        tab = "readme"
    end
    if self.state.details_tab == tab then
        return
    end
    self.state.details_tab = tab
    self:reset_scroll()
    self:refresh()
end

function App:load_package_release_notes(pkg)
    local package_id = tostring(pkg and (pkg.id or pkg.name) or "")
    if package_id == "" then return end
    local prerelease = self.state.beta_updates or self.state.alpha_updates
    local notes_url = Models.release_notes_url(pkg, prerelease)
    if notes_url == "" then return end
    self.state.release_notes_cache = self.state.release_notes_cache or {}
    local cache_key = package_id .. ":" .. notes_url
    local cached = self.state.release_notes_cache[cache_key]
    if cached == nil then
        Modals.status(_("Loading release notes..."))
        local ok, data, status_code = self.client:get_package_release_notes(package_id, prerelease)
        Modals.close_status()
        if not ok then
            local error_code = content_load_error_code(status_code, data)
            log_content_load_error("release notes", package_id, data, error_code)
            -- Not cached, like a failed README: the next visit tries again.
            cached = { error_code = error_code, error = tostring(data or "") }
        else
            cached = type(data) == "table" and {
                body = tostring(data.release_notes or ""),
                tag = tostring(data.version or ""),
                base_url = tostring(data.release_notes_base_url or ""),
                image_base_url = tostring(data.release_notes_image_base_url or ""),
            } or {}
            self.state.release_notes_cache[cache_key] = cached
        end
    end
    pkg.release_notes = cached.body or ""
    pkg.release_notes_tag = cached.tag or ""
    pkg.release_notes_base_url = cached.base_url or ""
    pkg.release_notes_image_base_url = cached.image_base_url or ""
    pkg.release_notes_error_code = cached.error_code
    pkg.release_notes_error = cached.error
end

function App:go_back_from_details()
    local origin = self.state.details_origin
    self.state.details_origin = nil
    if origin then
        if origin.page == "source_details" and origin.repo then
            self.state.current_repo = origin.repo
            self:show_source_details(origin.repo.name)
            return
        elseif origin.page == "category_details" and origin.category then
            self.state.current_category = origin.category
            self:show_category_details(origin.category.id)
            return
        elseif origin.page == "installed" and origin.installed_folder then
            self:show_installed(origin.installed_folder)
            return
        end
    end
    self:navigate(self.state.details_from or "search")
end

function App:go_back()
    local page = self.state.page
    if page == "installed" and self.state.installed_folder then
        self:close_installed_folder()
    elseif page == "category_details" then
        local state = self.state.readerbackdrop or {}
        local groups = state.groups
        local category = self.state.current_category or {}
        if groups and category.id == "screensavers"
                and (groups.kind == "collections" and (state.collection or "") ~= ""
                    or groups.kind == "tags" and (state.tag or "") ~= "") then
            self:show_readerbackdrop_group_list()
        else
            self:show_categories()
        end
    elseif page == "readerbackdrop_groups" then
        self:set_readerbackdrop_collection(nil)
    elseif page == "source_details" then
        self:show_sources()
    elseif page == "package_details" then
        self:go_back_from_details()
    elseif page == "queue" then
        self:close_queue()
    elseif page == "advanced_settings" or page == "updates_settings" or page == "about_settings" then
        self:show_settings()
    elseif page == "settings" then
        self:close_settings()
    else
        self:quit()
    end
end

function App:close_installed_folder()
    self.state.installed_folder = nil
    self:show_installed()
end

function App:show_debug()
    self.state.page = "debug"
    self.state.active_tab = "debug"
    if not self:ensure_backend() then return end
    self:set_loading(_("Loading log..."))
    local ok, log_text = self.client:get_log(500)
    if not ok then
        self:set_error(_("Could not read log: ") .. tostring(log_text))
        self.state.log_lines = {}
        return
    end
    log_text = tostring(log_text or ""):gsub("%d%d%d%d%-%d%d%-%d%dT(%d%d:%d%d):%d%dZ", "%1")
    log_text = Util.reverse_lines(log_text)
    if log_text == "" then
        log_text = _("Log is empty.")
    end
    self.state.log_lines = Util.split_lines(log_text)
    self:clear_status()
    self:refresh()
end

function App:sorted_packages(kind, packages)
    return Models.sort_packages(packages, self.state.sorts[kind], kind == "installed_images" and "installed" or kind)
end

function App:sorted_repos(repos)
    return Models.sort_repos(repos, self.state.sorts.sources)
end

function App:set_filter(kind, value)
    if kind == "readerbackdrop" then
        self:show_readerbackdrop_groups(self.state.readerbackdrop.groups.kind, 1, value)
        return
    end
    self.state.filters[kind] = value or ""
    if kind == "categories" then
        self:reset_scroll("categories")
    elseif kind == "category" and self.state.current_category then
        self:reset_scroll("category:" .. tostring(self.state.current_category.id))
    elseif kind == "source" and self.state.current_repo then
        self:reset_scroll("source:" .. tostring(self.state.current_repo.name))
    else
        self:reset_scroll("search")
    end
    if (kind == "category" and self.state.current_category
            and (self.state.current_category.id == "screensavers"
                or self.state.current_category.id == "wallpapers"))
            or (kind == "source" and self.state.current_repo
                and self.state.current_repo.name == Constants.REPO_READERBACKDROP_NAME) then
        -- The API cannot search a collection: its loaded images are filtered.
        if readerbackdrop_collection(self.state) == "" then
            self:load_readerbackdrop_page(1, self.state.filters[kind])
        end
    end
    if kind == "categories" then
        self:show_categories()
    elseif kind == "category" and self.state.current_category then
        self:show_category_details(self.state.current_category.id)
    elseif kind == "source" and self.state.current_repo then
        self:show_source_details(self.state.current_repo.name)
    else
        self:show_search()
    end
end

function App:set_sort(kind, value)
    value = value or (kind == "readerbackdrop" and "count" or kind == "readerbackdrop_collections" and "likes"
        or kind == "search" and "published_at_desc" or "stars")
    local groups = kind == "readerbackdrop" and "tags" or kind == "readerbackdrop_collections" and "collections"
    if groups then
        -- Load more pages the open list: it keeps its sort unless the new first page loads.
        local previous = self.state.sorts[kind]
        self.state.sorts[kind] = value
        if self:show_readerbackdrop_groups(groups, 1, self.state.filters.readerbackdrop) then
            App.save_setting("sorts", self.state.sorts)
        else
            self.state.sorts[kind] = previous
        end
        return
    end
    self.state.sorts[kind] = value
    App.save_setting("sorts", self.state.sorts)
    self:reset_scroll(self:scroll_key())
    if kind == "installed" or kind == "installed_images" then
        self:show_installed()
    elseif kind == "sources" then
        self:show_sources()
    elseif kind == "category" and self.state.current_category then
        self:show_category_details(self.state.current_category.id)
    elseif kind == "source" and self.state.current_repo then
        self:show_source_details(self.state.current_repo.name)
    else
        self:show_search()
    end
end

function App:set_installed_category_filter(category_id)
    local category = Models.category_for_id(category_id, self.state.show_kindle_scriptlets)
    self.state.filters.installed = category and category.id or ""
    self.state.installed_folder = nil
    self:reset_scroll("installed")
    self:show_installed()
end

function App:prompt_installed_category_filter()
    local current = self.state.filters.installed or ""
    local rows = {
        {
            text = _("All categories"),
            checked_func = function() return current == "" end,
            callback = function() self:set_installed_category_filter("") end,
        },
    }
    for _i, category in ipairs(Models.category_cards(
            self.state.installed_packages, self.state.show_kindle_scriptlets)) do
        local item = category
        table.insert(rows, {
            text = Models.category_label(item) .. " (" .. tostring(item.count) .. ")",
            checked_func = function() return current == item.id end,
            callback = function() self:set_installed_category_filter(item.id) end,
        })
    end
    Modals.actions(_("Filter by category"), rows, { show_cancel = false, align = "left" })
end

function App:prompt_sort(kind)
    local current = self.state.sorts[kind] or (kind == "readerbackdrop" and "count" or kind == "readerbackdrop_collections" and "likes"
        or kind == "search" and "published_at_desc" or "stars")
    local title = kind == "sources" and _("Sort sources") or _("Sort packages")
    local function selected(key)
        return function() return current == key end
    end
    if kind == "readerbackdrop" then
        Modals.actions(_("Sort tags"), {
            {
                icon = "wallpaper",
                text = _("Most images"),
                checked_func = selected("count"),
                callback = function() self:set_sort(kind, "count") end,
            },
            {
                icon = "sort_asc",
                text = _("Name (A-Z)"),
                checked_func = selected("name_asc"),
                callback = function() self:set_sort(kind, "name_asc") end,
            },
        }, { show_cancel = false, align = "left" })
        return
    end
    if kind == "readerbackdrop_collections" then
        -- The orders ReaderBackdrop offers; the API cannot sort by name or size.
        Modals.actions(_("Sort collections"), {
            {
                icon = "star",
                text = _("Most liked"),
                checked_func = selected("likes"),
                callback = function() self:set_sort(kind, "likes") end,
            },
            {
                icon = "wallabag",
                text = _("Most followed"),
                checked_func = selected("follows"),
                callback = function() self:set_sort(kind, "follows") end,
            },
            {
                icon = "date",
                text = _("Newest"),
                checked_func = selected("newest"),
                callback = function() self:set_sort(kind, "newest") end,
            },
        }, { show_cancel = false, align = "left" })
        return
    end
    if kind == "installed" or kind == "installed_images" or kind == "sources" then
        local rows = {
            {
                icon = "sort_asc",
                text = _("Name (A-Z)"),
                checked_func = selected("name_asc"),
                callback = function() self:set_sort(kind, "name_asc") end,
            },
            {
                icon = "sort_desc",
                text = _("Name (Z-A)"),
                checked_func = selected("name_desc"),
                callback = function() self:set_sort(kind, "name_desc") end,
            },
        }
        if kind == "installed" or kind == "installed_images" then
            table.insert(rows, {
                icon = "date",
                text = _("Installed date (newest first)"),
                checked_func = selected("installed_at_desc"),
                callback = function() self:set_sort(kind, "installed_at_desc") end,
            })
            table.insert(rows, {
                icon = "date",
                text = _("Installed date (oldest first)"),
                checked_func = selected("installed_at_asc"),
                callback = function() self:set_sort(kind, "installed_at_asc") end,
            })
        end
        Modals.actions(title, rows, { show_cancel = false, align = "left" })
        return
    end
    local downloads = kind == "category" and self.state.current_category
            and (self.state.current_category.id == "screensavers"
                or self.state.current_category.id == "wallpapers")
        or kind == "source" and self.state.current_repo
            and self.state.current_repo.name == Constants.REPO_READERBACKDROP_NAME
    local rows = {
        {
            icon = downloads and "download" or "star",
            text = downloads and _("Downloads") or _("Stars"),
            checked_func = selected("stars"),
            callback = function() self:set_sort(kind, "stars") end,
        },
        {
            icon = "sort_asc",
            text = _("Name"),
            checked_func = selected("name"),
            callback = function() self:set_sort(kind, "name") end,
        },
    }
    if kind == "search" then
        table.insert(rows, 1, {
            icon = "date",
            text = _("Recently updated"),
            checked_func = selected("published_at_desc"),
            callback = function() self:set_sort(kind, "published_at_desc") end,
        })
    end
    if downloads then
        table.insert(rows, {
            icon = "date",
            text = _("Date added (newest first)"),
            checked_func = selected("published_at_desc"),
            callback = function() self:set_sort(kind, "published_at_desc") end,
        })
        table.insert(rows, {
            icon = "date",
            text = _("Date added (oldest first)"),
            checked_func = selected("published_at_asc"),
            callback = function() self:set_sort(kind, "published_at_asc") end,
        })
    end
    Modals.actions(title, rows, { show_cancel = false, align = "left" })
end

function App:prompt_filter(kind)
    local title = _("Search packages")
    local hint = _("Search...")
    if kind == "readerbackdrop" then
        title = self.state.readerbackdrop.groups.kind == "tags" and _("Search tags") or _("Search collections")
    elseif kind == "categories" then
        title = _("Search categories")
        hint = _("Search categories...")
    elseif kind == "category" then
        title = _("Search") .. " " .. Models.category_label(self.state.current_category)
        hint = _("Search category...")
    elseif kind == "source" then
        title = _("Search source")
        hint = _("Search source...")
    end
    Modals.search(title, self.state.filters[kind] or "", hint, function(text)
        self:set_filter(kind, Util.trim(text))
    end)
end

function App:prompt_add_source(on_added)
    Modals.input(_("Add Source"), "", "https://example.com/repo", _("Add"), function(url)
        self:add_source(Util.trim(url), on_added)
    end)
end

function App:add_source(url, on_added)
    if url == "" then
        Modals.info(_("Please enter a URL."))
        return
    end
    Modals.info(_("Detecting repo..."))
    local name, err = self:detect_repo_name(url)
    if not name then
        Modals.info(err or _("Could not detect repo format."))
        return
    end
    local ok, data = self.client:add_repo(name, url)
    if ok then
        self.state.repos = {}
        if on_added then
            on_added()
        else
            self:show_sources()
        end
    else
        Modals.info(_("Could not add source: ") .. tostring(data))
    end
end

function App:detect_repo_name(url)
    local normalized = url:lower():gsub("/+$", "")
    if normalized == Constants.REPO_READERBACKDROP_URL
            or normalized == "https://readerbackdrop.com" then
        return Constants.REPO_READERBACKDROP_NAME
    end
    local base = url:gsub("/+$", "") .. "/"
    local ok, data = self.client:request("GET", base .. "manifest.json", nil)
    if ok and type(data) == "table" and type(data.repo) == "table" and data.repo.name then
        return data.repo.name
    end

    ok, data = self.client:request("GET", base .. "registry.json", nil)
    if ok and type(data) == "table" then
        local kf_host = Constants.REPO_KINDLEFORGE_URL:gsub("^https?://", ""):gsub("/+$", "")
        if url:find(kf_host, 1, true) then
            return Constants.REPO_KINDLEFORGE_NAME
        end
        if data[1] and data[1].uri then
            return tostring(data[1].uri):match("^([^/]+)") or data[1].uri
        end
    end

    return nil, _("Could not detect repo format.")
end

function App:confirm_remove_source(name)
    Modals.confirm(_("Remove source ") .. I18n.dynamic_or(name, _("Source")) .. "?", _("Remove"), function()
        local ok, data = self.client:remove_repo(name)
        if ok then
            self.state.repos = {}
            if name == Constants.REPO_READERBACKDROP_NAME then
                -- The backend drops its loaded images along with the source.
                self.state.packages = {}
                self.state.readerbackdrop = new_readerbackdrop_state()
            end
            self:show_sources()
        else
            Modals.info(_("Could not remove source: ") .. tostring(data))
        end
    end)
end

function App:install_cli()
    if self.daemon:install_cli_wrapper() then
        Modals.notice(_("ZenPM command-line interface installed."))
    else
        Modals.info(_("Could not install the ZenPM command-line wrapper."))
    end
end

function App:perform_package_action(pkg, on_done)
    if Models.is_unmanaged_patch(pkg) then
        self:show_unmanaged_patch_modify(pkg, on_done)
        return
    end
    if Models.is_installed_patch_item(pkg) then
        self:show_patch_modify(pkg, on_done)
        return
    end
    if Models.is_icon_pack_package(pkg) then
        local assets = Models.package_assets(pkg)
        if pkg.icon_pack_asset then
            Modals.package_modify(pkg, {
                title_icon = self:package_icon_file(pkg),
                update = pkg.update_available and function()
                    self:queue_package_action(pkg, "update", pkg.icon_pack_asset, nil)
                end or nil,
                reinstall = function()
                    self:queue_package_action(pkg, "reinstall", pkg.icon_pack_asset, nil)
                end,
                uninstall = function()
                    self:queue_package_action(pkg, "uninstall", pkg.icon_pack_asset, nil)
                end,
            })
        elseif #assets == 1 and not Models.patch_file_installed(pkg, assets[1].asset) then
            self:confirm_package_asset_action(pkg, assets[1], on_done)
        else
            self:show_package_details(pkg.id or pkg.name, self.state.active_tab, false, "iconpacks")
        end
        return
    end
    if Models.is_patch_package(pkg) then
        -- Patch packages manage individual files; the details page lists each
        -- patch with a per-file install/uninstall toggle.
        self:show_package_details(pkg.id or pkg.name, self.state.active_tab, false, "patches")
        return
    end
    if pkg.installed and pkg.update_available and not self.state.advanced then
        self:confirm_package_action(pkg, "update", on_done)
        return
    end
    if pkg.installed then
        local is_koplugin = package_is_koreader_plugin(pkg)
        local has_versions = not Models.is_direct_asset_package(pkg)
            and (Models.has_version_history(pkg)
                or (self.state.direct_github and package_supports_direct_github(pkg)))
        local image_path = installed_image_path(self, pkg)
        local can_set_image = image_path and (
            installed_image_target_available(self, "wallpapers")
                and not installed_image_is_active(self, pkg, "wallpapers")
            or installed_image_target_available(self, "screensavers")
                and not installed_image_is_active(self, pkg, "screensavers")
        )
        Modals.package_modify(pkg, {
            title_icon = self:package_icon_file(pkg),
            info = self.state.page ~= "package_details" and function()
                self:show_package_details(pkg.id or pkg.name, self.state.active_tab)
            end or nil,
            set_image = can_set_image and function()
                self:prompt_installed_image_target(pkg, on_done)
            end or nil,
            update = pkg.update_available and function()
                self:confirm_package_action(pkg, "update", on_done)
            end or nil,
            reinstall = package_is_kindle_only(pkg) and function()
                self:confirm_package_action(pkg, "reinstall", on_done)
            end or nil,
            updates_ignored = pkg.update_ignored == true,
            toggle_updates = function()
                self:prompt_package_updates(pkg)
            end,
            disabled = is_koplugin and is_plugin_disabled(pkg) or nil,
            enable_disable = is_koplugin and function()
                self:toggle_enable(pkg, "plugin", on_done)
            end or nil,
            downgrade = has_versions and not package_is_kindle_only(pkg) and function()
                self:prompt_package_versions(pkg, on_done)
            end or nil,
            uninstall = function()
                self:confirm_package_action(pkg, "uninstall", on_done)
            end,
        })
    elseif Models.has_version_history(pkg) and not Models.is_direct_asset_package(pkg)
        and not package_is_kindle_only(pkg) then
        self:prompt_default_package_version(pkg, on_done, "install")
    else
        self:confirm_package_action(pkg, "install", on_done)
    end
end

function App:show_unmanaged_patch_modify(pkg, on_done)
    local asset = pkg.patch_asset
    Modals.package_modify(pkg, {
        title_icon = self:package_icon_file(pkg),
        manage_only = true,
        disabled = is_patch_disabled(pkg),
        enable_disable = function()
            self:toggle_enable(pkg, "patch", on_done)
        end,
        uninstall = function()
            self:confirm_remove_unmanaged_patch(asset, on_done)
        end,
    })
end

function App:show_patch_modify(pkg, on_done)
    local asset = pkg.patch_asset
    Modals.package_modify(pkg, {
        title_icon = self:package_icon_file(pkg),
        info = self.state.page ~= "package_details" and function()
            self:show_package_details(pkg.id or pkg.name, self.state.active_tab)
        end or nil,
        disabled = is_patch_disabled(pkg),
        enable_disable = function()
            self:toggle_enable(pkg, "patch", on_done)
        end,
        uninstall = function()
            self:confirm_patch_item_action(pkg, "uninstall", asset, on_done)
        end,
    })
end

-- Report whether a package is currently disabled the native KOReader way.
-- Dispatches to the plugin (plugins_disabled) or patch (.disabled file) check.
-- Returns false for anything that can't be toggled.
function App:package_disabled(pkg)
    if Models.is_installed_patch_item(pkg) then
        return is_patch_disabled(pkg)
    end
    if package_is_koreader_plugin(pkg) then
        return is_plugin_disabled(pkg)
    end
    return false
end

-- Toggle enable/disable natively (settings flag for plugins, file rename for
-- patches). No backend call is needed; KOReader applies the change on restart.
function App:toggle_enable(pkg, kind, on_done)
    -- Enabling or disabling is instant and needs no queue, but not while the
    -- queue is changing this package's files.
    local progress = self.state and self.state.package_progress
    if progress and type(progress.op) == "table" and progress.op.id ~= nil
        and progress.op.id == (pkg.id or pkg.name) then
        Modals.info(string.format(_("%s is being changed. Try again when it finishes."),
            Models.package_display_name(pkg, _("Package"))))
        return
    end
    local disabled = self:package_disabled(pkg)
    local name = Models.package_display_name(pkg, _("Package"))
    local verb = disabled and _("enable") or _("disable")
    local ok, err
    if kind == "patch" then
        ok, err = set_patch_disabled(pkg.patch_asset, not disabled)
    else
        ok, err = set_plugin_disabled(pkg, not disabled)
    end
    if not ok then
        Modals.info_for(_("Could not ") .. verb .. " " .. name .. ": " .. tostring(err),
            Constants.PACKAGE_NOTICE_SECONDS)
        return
    end
    if on_done then on_done() end
    Modals.restart_koreader(_("Restart KOReader to apply the changes."), function(reopen_after_restart)
        self:restart_koreader(reopen_after_restart)
    end)
end

function App:confirm_patch_item_action(pkg, action, asset, on_done)
    local name = tostring(asset or pkg.patch_asset or pkg.name or "")
    if name == "" then
        Modals.info(_("Patch has no file name."))
        return
    end
    self:queue_package_action(pkg, action, name, nil)
end

function App:confirm_remove_unmanaged_patch(asset, on_done)
    Modals.confirm(
        _("Are you sure you want to remove ") .. tostring(asset) .. "?",
        _("Remove"),
        function()
            local ok, err = remove_patch_file(asset)
            if not ok then
                Modals.info_for(_("Could not remove patch: ") .. tostring(err), Constants.PACKAGE_NOTICE_SECONDS)
                return
            end
            if on_done then on_done() end
            self:show_installed()
        end
    )
end

-- Show installable releases for a package. Each version maps to an
-- update/reinstall/downgrade action based on its relation to the installed
-- version. Prereleases are hidden unless the user enabled ZenPM beta updates.
-- The list is paged VERSIONS_PER_PAGE at a time in the UI.
local VERSIONS_PER_PAGE = 5

local function version_action(current, tag)
    if current == nil or current == "" then return "install" end
    if version_gt(tag, current) then return "update" end
    if version_gt(current, tag) then return "downgrade" end
    return "reinstall"
end

function App:load_package_releases(pkg, allow_empty)
    Modals.status(_("Loading available versions..."))
    local direct_github = self.state and self.state.direct_github and package_supports_direct_github(pkg)
    local ok, data = true, direct_github and type(pkg.github_releases) == "table"
        and { releases = pkg.github_releases } or nil
    if not data then
        ok, data = self.client:get_package_releases(pkg.id or pkg.name, direct_github)
        if ok and direct_github and type(data) == "table" and type(data.releases) == "table" then
            pkg.github_releases = data.releases
        end
    end
    Modals.close_status()
    if not ok then
        Modals.info(_("Could not load available versions: ") .. tostring(data))
        return
    end
    local allow_prerelease = self.state.beta_updates
    local allow_alpha = self.state.alpha_updates and package_id(pkg) == "zen-ui"
    local releases = {}
    for _i, release in ipairs(type(data) == "table" and data.releases or {}) do
        local alpha = tostring(release.tag_name or ""):lower():find("-alpha", 1, true) ~= nil
        if release.tag_name and ((alpha and allow_alpha)
                or (not alpha and (not release.prerelease or (allow_prerelease and not allow_alpha)))) then
            table.insert(releases, release)
        end
    end
    if direct_github then
        table.sort(releases, function(a, b) return version_gt(a.tag_name, b.tag_name) end)
    end
    if #releases == 0 then
        if allow_empty then return releases end
        Modals.info(_("No installable versions were found."))
        return nil
    end
    return releases
end

function App:prompt_package_versions(pkg, on_done, fallback_action)
    local current = pkg.installed and (pkg.installed_version or pkg.version or "") or ""
    local source_fallback = fallback_action and package_uses_source(pkg)
    local releases = self:load_package_releases(pkg, source_fallback)
    if not releases then return end
    if #releases == 0 then
        self:queue_package_action(pkg, fallback_action, nil, nil)
        return
    end
    self:show_versions_page(pkg, releases, current, 1, on_done)
end

function App:prompt_latest_package_build(pkg, on_done, action)
    local source_fallback = package_uses_source(pkg)
    local releases = self:load_package_releases(pkg, source_fallback)
    if not releases then return end
    if #releases == 0 then
        self:queue_package_action(pkg, action or "install", nil, nil)
        return
    end
    self:choose_version_release(pkg, releases[1], action or "install", on_done)
end

function App:prompt_default_package_version(pkg, on_done, action)
    if self.state.manual_version_picker then
        self:prompt_package_versions(pkg, on_done, action)
        return
    end
    self:prompt_latest_package_build(pkg, on_done, action)
end

function App:show_versions_page(pkg, releases, current, page, on_done)
    local rows = {}
    local start_index = (page - 1) * VERSIONS_PER_PAGE + 1
    local last_index = math.min(start_index + VERSIONS_PER_PAGE - 1, #releases)
    for i = start_index, last_index do
        local release = releases[i]
        local action = version_action(current, release.tag_name)
        local label = tostring(release.tag_name)
        if not pkg.installed and i == 1 then
            label = label .. " (" .. _("Latest") .. ")"
        elseif action == "reinstall" then
            label = label .. " (" .. _("installed") .. ")"
        end
        if release.prerelease then
            label = label .. " (" .. _("prerelease") .. ")"
        end
        rows[#rows + 1] = {
            text = label,
            callback = function()
                self:choose_version_release(pkg, release, action, on_done)
            end,
        }
    end
    if last_index < #releases then
        rows[#rows + 1] = {
            text = _("Show more") .. " (" .. tostring(#releases - last_index) .. ")",
            callback = function()
                self:show_versions_page(pkg, releases, current, page + 1, on_done)
            end,
        }
    end
    Modals.actions(package_title(pkg, pkg.id or pkg.name) .. ": " .. _("Versions"), rows, { align = "left" })
end

function App:choose_version_release(pkg, release, action, on_done)
    local assets = type(release.assets) == "table" and release.assets or {}
    local rows = {}
    for _i, asset in ipairs(assets) do
        if asset.name and asset.name ~= "" then
            table.insert(rows, {
                text = asset.name,
                asset = asset.name,
                callback = function()
                    self:confirm_package_version(pkg, release.tag_name, action, asset.name, on_done)
                end,
            })
        end
    end
    if #rows == 0 then
        Modals.info(_("This release has no ZIP assets."))
        return
    end
    if #rows == 1 then
        self:confirm_package_version(pkg, release.tag_name, action, rows[1].asset, on_done)
        return
    end
    if not self.state.show_all_builds then
        self:confirm_package_version(pkg, release.tag_name, action, nil, on_done)
        return
    end
    Modals.actions(_("Choose a build for ") .. tostring(release.tag_name), rows)
end

function App:confirm_package_version(pkg, release_tag, action, asset, on_done)
    if pkg.installed and is_zenpm_package(pkg) then
        self:queue_self_reinstall(pkg, release_tag)
        return
    end
    self:queue_package_action(pkg, action, asset, { release = release_tag })
end

function App:confirm_package_action(pkg, action, on_done)
    local opts = action == "update" and pkg.latest_release and not Models.is_direct_asset_package(pkg)
        and not package_uses_source(pkg)
        and { release = pkg.latest_release } or nil
    self:start_package_action(pkg, action, on_done, opts)
end

function App:start_package_action(pkg, action, on_done, opts)
    local id = pkg.id or pkg.name
    if not id then
        Modals.info(_("Package has no id."))
        return
    end
    if action == "update" and is_zenpm_package(pkg) then
        self:queue_self_update(pkg, opts)
        return
    end
    if action_installs_package(action) and self.state and self.state.direct_github
        and package_supports_direct_github(pkg) then
        self:prompt_default_package_version(pkg, on_done, action)
        return
    end
    if action_installs_package(action) then
        -- Direct catalog assets and Kindle-only packages do not need a cached release asset.
        if Models.is_direct_asset_package(pkg) or package_is_kindle_only(pkg) then
            self:queue_package_action(pkg, action, nil, opts)
            return
        end
        local ok, info = self.client:get_package_assets(id)
        local has_candidates = type(info) == "table" and info.needs_choice
            and type(info.candidates) == "table" and #info.candidates > 0
        if not ok then
            if Models.has_version_history(pkg) then
                self:prompt_default_package_version(pkg, on_done, action)
                return
            end
            Modals.info(_("Could not determine which build to install: ") .. tostring(info))
            return
        end
        if Models.has_version_history(pkg)
            and (type(info) ~= "table" or ((not info.auto or info.auto == "") and not has_candidates)) then
            self:prompt_default_package_version(pkg, on_done, action)
            return
        end
        if has_candidates then
            self:choose_package_asset(pkg, action, info.candidates, on_done, opts)
            return
        end
    end
    self:queue_package_action(pkg, action, nil, opts)
end

function App:choose_package_asset(pkg, action, candidates, on_done, opts)
    local rows = {}
    for _i, asset in ipairs(candidates) do
        local name = asset.asset
        if name and name ~= "" then
            local label = name
            if asset.arch and asset.arch ~= "" then
                label = tostring(asset.arch) .. " — " .. name
            end
            table.insert(rows, {
                text = label,
                callback = function()
                    local queued = self:queue_package_action(pkg, action, name, opts)
                    if opts and opts.on_queued then opts.on_queued(queued) end
                end,
            })
        end
    end
    if #rows == 0 then
        local queued = self:queue_package_action(pkg, action, nil, opts)
        if opts and opts.on_queued then opts.on_queued(queued) end
        return
    end
    local title = Models.is_patch_package(pkg)
        and (_("Choose a patch for ") .. package_title(pkg, pkg.id or pkg.name))
        or (_("Choose a build for ") .. package_title(pkg, pkg.id or pkg.name))
    Modals.actions(title, rows, { cancel_callback = opts and opts.on_cancel })
end

function App:confirm_package_asset_action(pkg, asset, on_done)
    if not asset or not asset.asset or asset.asset == "" then
        Modals.info(_("Package asset has no file name."))
        return
    end
    local patch_name = tostring(asset.asset)
    if Models.patch_file_installed(pkg, patch_name) then
        self:queue_package_action(pkg, "uninstall", patch_name, nil)
        return
    end
    self:queue_package_action(pkg, "install", patch_name, nil)
end

function App:run_package_action(pkg, action, asset, on_done, opts)
    local backend_action = backend_action_for(action)
    local id = pkg.id or pkg.name
    local is_patch = Models.is_patch_package(pkg)
    local is_icon_pack = Models.is_icon_pack_package(pkg)
    local font_reset = action == "uninstall" and Models.is_font_package(pkg)
        and reset_active_font_before_uninstall(pkg)
    if font_reset then
        self:defer_font_uninstall(pkg, asset)
        -- The pending list now owns the removal. Finish the other actions
        -- so the requested restart can run at the end of the batch.
        if opts and opts.batch and opts.on_result then opts.on_result(true) end
        return
    end
    local display_name = is_patch and asset and asset ~= ""
        and (_("patch") .. " " .. tostring(asset))
        or package_title(pkg, id)
    local batch = opts and opts.batch
    local op = {
        id = id,
        name = display_name,
        action = action,
        asset = asset,
        is_patch = is_patch,
        is_icon_pack = is_icon_pack,
        patch_was_installed = (is_patch or is_icon_pack) and Models.patch_file_installed(pkg, asset) or false,
        was_installed = pkg.installed and true or false,
        is_plugin = package_is_koreader_plugin(pkg),
        target_version = opts and opts.release or pkg.latest_version,
        prompt_restart = font_reset or (package_is_koreader_plugin(pkg) or is_patch or is_icon_pack)
            and (action_installs_package(action) or action == "uninstall"),
        settings_deleter = opts and opts.settings_deleter or nil,
        on_done = on_done,
        on_result = opts and opts.on_result or nil,
    }
    self.busy = true
    App.set_package_progress(self, op, batch)
    local closes_book = action == "update" or package_is_koreader_plugin(pkg) or is_patch

    local function start()
        op.failure_baseline = self:package_action_failure_stats({ id = id, action = action })
        local direct_github = self.state and self.state.direct_github
            and package_supports_direct_github(pkg)
        local ok, response = true, nil
        if closes_book then
            ok, response = App.close_book_before_update(self)
        end
        if ok then
            ok, response = self.client:package_action(id, backend_action, asset, opts and opts.release or nil, direct_github)
        end
        if not ok then
            self.busy = false
            local message = _("Failed to start package action: ") .. tostring(response)
            if op.on_result then
                op.on_result(false, message)
            else
                Modals.info_for(message, Constants.PACKAGE_ERROR_NOTICE_SECONDS)
            end
            return
        end
        op.operation_id = type(response) == "table" and response.operation_id or nil
        self:poll_package_action(op, 1)
    end

    if closes_book then
        wait_for_book(self, op, batch, start)
    else
        start()
    end
end

-- Buttons for the progress of a queued action: cancel it and go on with the
-- queue, or cancel it and the rest of the queue. Actions not yet run stay
-- queued either way.
function App:queue_cancel_buttons(op, batch)
    if type(batch) ~= "table" or (batch.stop_requested and op.cancel_requested) then return nil end
    local remaining = not batch.stop_requested and type(batch.operations) == "table" and batch.index
        and batch.index < #batch.operations
    local buttons = {}
    if not op.cancel_requested then
        table.insert(buttons, {
            text = remaining and _("Cancel this") or _("Cancel"),
            callback = function() App.cancel_queue_operation(self, op, batch, false) end,
        })
    end
    if remaining then
        table.insert(buttons, {
            text = _("Cancel all"),
            callback = function() App.cancel_queue_operation(self, op, batch, true) end,
        })
    end
    return #buttons > 0 and buttons or nil
end

function App:cancel_queue_operation(op, batch, stop_queue)
    if self.active_batch ~= batch or batch.finishing then return end
    local progress = self.state.package_progress
    if stop_queue then batch.stop_requested = true end
    if not progress or progress.batch ~= batch or progress.position ~= batch.index or progress.no_cancel then return end
    if not stop_queue and progress.op ~= op then return end
    op = progress.op
    local stopping = not op.cancel_requested
    op.cancel_requested = true
    -- An action still waiting for a book to close has not started.
    if op.waiting_for_book then op.cancel_accepted = true end
    if stopping and op.operation_id and self.client
        and type(self.client.cancel_package_operation) == "function" then
        local ok, result, code = self.client:cancel_package_operation(op.operation_id)
        if not ok and code ~= 404 and code ~= 405 and code ~= 501 then
            op.cancel_requested = nil
            Modals.info_for(_("Could not cancel: ") .. tostring(result), Constants.PACKAGE_ERROR_NOTICE_SECONDS)
        end
        -- Older backends cannot cancel: the action finishes as before.
        op.cancel_accepted = ok and type(result) == "table" and result.cancel_requested == true
            and result.status == "running" and not result.applying
    end
    -- The banner says what happens next; it stays until the queue ends.
    App.repaint_package_progress(self)
end

-- Progress of the running queue, drawn as a banner above the tabs while the
-- reader keeps browsing. state.package_progress holds the action in
-- progress: op (as run_package_action builds it), the batch it belongs to,
-- its position in the batch, and what the backend last reported.
-- Lays the view out again for a banner that appears or goes.
local function relayout_progress(app)
    local view = app.view
    if view and type(view.refresh) == "function" then App.refresh(app) end
end

function App:set_package_progress(op, batch, no_cancel)
    if not self.state then return end
    local shown = self.state.package_progress ~= nil
    self.state.package_progress = {
        op = op,
        batch = batch,
        position = type(batch) == "table" and batch.index or nil,
        no_cancel = no_cancel,
    }
    if shown then
        App.repaint_package_progress(self)
    else
        self.package_progress_key = nil
        relayout_progress(self)
    end
end

function App:clear_package_progress()
    if not (self.state and self.state.package_progress) then return end
    self.state.package_progress = nil
    self.package_progress_key = nil
    relayout_progress(self)
end

-- Records the backend's progress for op, if op is the action shown.
function App:update_package_progress(op, status)
    local progress = self.state and self.state.package_progress
    if not progress or progress.op ~= op or type(status) ~= "table" then return end
    progress.stage = status.stage
    progress.current = status.current_package
    progress.done = tonumber(status.bytes_done) or 0
    progress.total = tonumber(status.bytes_total) or 0
    App.repaint_package_progress(self)
end

local function format_bytes(bytes)
    if bytes < 1024 * 1024 then
        return string.format(_("%d KB"), math.ceil(bytes / 1024))
    end
    return string.format(_("%.1f MB"), bytes / (1024 * 1024))
end

-- What the banner shows: title, detail, percent (nil when the size is not
-- known), fill (0 to 1) and a key that changes when the drawing should.
function App:package_progress_view()
    local progress = self.state and self.state.package_progress
    if not progress or type(progress.op) ~= "table" then return nil end
    local op, batch = progress.op, progress.batch
    local title = action_progress(op.action) .. " " .. tostring(op.name or "")
    local count = type(batch) == "table" and type(batch.operations) == "table" and #batch.operations or 0
    if count > 1 and progress.position then
        title = string.format(_("Queue %d/%d: "), progress.position, count) .. title
    end
    local done, total = progress.done or 0, progress.total or 0
    local detail, percent, fill, step
    if op.action == "check" then
        title = op.name
        detail = _("Checking for update...")
        step = "check"
    elseif op.waiting_for_book and not op.cancel_requested then
        detail = _("Waiting for the book to close...")
        step = "book"
    elseif op.cancel_requested then
        local stopping = type(batch) == "table" and batch.stop_requested
        if op.cancel_accepted then
            detail = stopping and _("Cancelling the queue...") or _("Cancelling...")
        else
            detail = stopping and _("Finishing this, then stopping the queue...")
                or _("Finishing before it stops...")
        end
        step = "cancel"
    elseif progress.stage == "downloading" then
        if total > 0 then
            percent = math.max(0, math.min(100, math.floor(done * 100 / total)))
            fill = percent / 100
            detail = string.format(_("Downloading · %s of %s"), format_bytes(done), format_bytes(total))
            -- Redraw every 2%: each redraw is an e-ink refresh.
            step = "d" .. math.floor(percent / 2)
        else
            detail = string.format(_("Downloading · %s"), format_bytes(done))
            step = "d" .. math.floor(done / (256 * 1024))
        end
    elseif progress.stage == "installing" then
        detail = _("Installing...")
        fill = 1
        step = "i"
    else
        detail = _("Please wait...")
        step = "w"
    end
    if progress.current and progress.current ~= "" and progress.stage then
        detail = tostring(progress.current) .. " · " .. detail
    end
    -- The banner shows its cancel button while there is something to cancel.
    local cancellable = not progress.no_cancel and App.queue_cancel_buttons(self, op, batch) ~= nil
    return {
        title = title,
        detail = detail,
        percent = percent,
        fill = fill,
        cancellable = cancellable,
        key = title .. "|" .. tostring(progress.current or "") .. "|" .. step .. (cancellable and "|x" or ""),
    }
end

-- Redraws the banner when what it shows has changed. The view paints just
-- the banner, so the page under it is not redrawn every second.
function App:repaint_package_progress()
    local shown = App.package_progress_view(self)
    local key = shown and shown.key or nil
    if key == self.package_progress_key then return end
    self.package_progress_key = key
    local view = self.view
    if view and type(view.repaint_progress_banner) == "function" then
        view:repaint_progress_banner()
    else
        relayout_progress(self)
    end
end

-- The banner's cancel button. A lone action is cancelled at once; while
-- more are queued it asks whether to cancel just this one or all of them.
function App:cancel_package_progress()
    local progress = self.state and self.state.package_progress
    if not progress or progress.no_cancel then return end
    local op, batch = progress.op, progress.batch
    local buttons = App.queue_cancel_buttons(self, op, batch)
    if not buttons then return end
    local remaining = not batch.stop_requested and type(batch.operations) == "table" and batch.index
        and batch.index < #batch.operations
    if not remaining then
        buttons[1].callback()
        return
    end
    local shown = App.package_progress_view(self)
    Modals.actions(shown and shown.title or _("Queue"), buttons)
end

-- Tapping the rest of the banner opens the queue.
function App:show_package_progress_queue()
    if self:queue_count() > 0 then self:show_queue() end
end

function App:package_action_failure_stats(op)
    local ok, log_text = self.client:get_log(200, PACKAGE_POLL_TIMEOUT)
    if not ok or type(log_text) ~= "string" then
        return 0, nil
    end
    local needle = "Package " .. tostring(op.id) .. " " .. backend_action_for(op.action) .. " failed: "
    local count = 0
    local detail = nil
    for _i, line in ipairs(Util.split_lines(log_text)) do
        local pos = line:find(needle, 1, true)
        if pos then
            count = count + 1
            detail = line:sub(pos + #needle)
        end
    end
    detail = detail and Util.trim(detail) ~= "" and Util.trim(detail) or nil
    return count, detail
end

function App:package_action_failure_detail(op)
    local count, detail = self:package_action_failure_stats(op)
    if count > (op.failure_baseline or 0) then
        return detail or _("Check the debug log for details.")
    end
    return nil
end

function App:package_action_succeeded(op, pkg)
    if (op.is_patch or op.is_icon_pack) and op.asset and op.asset ~= "" then
        local now_installed = Models.patch_file_installed(pkg, op.asset)
        if op.action == "uninstall" then
            return op.patch_was_installed and not now_installed
        end
        return now_installed
    end
    if op.action == "uninstall" then
        return op.was_installed and (not pkg or not pkg.installed)
    end
    if op.target_version and op.target_version ~= "" then
        return pkg and pkg.installed
            and normalized_version(pkg.installed_version or pkg.version) == normalized_version(op.target_version)
    end
    if op.action == "downgrade" then
        return pkg and pkg.installed
            and normalized_version(pkg.installed_version or "") == normalized_version(op.target_version or "")
    end
    return pkg and pkg.installed
end

function App:update_zenfm_android_companion(op, pkg)
    if op.action ~= "update" or tostring(op.id or ""):lower() ~= "zenfm" then return true end
    if not (self.daemon and type(self.daemon.is_android) == "function" and self.daemon:is_android()) then
        return true
    end
    local plugin = koreader_plugin_instance(pkg)
    local daemon = plugin and plugin.daemon
    if not daemon or type(daemon.open_android) ~= "function" then
        return false, _("ZenFM's Android companion updater is unavailable.")
    end
    local called, ok, detail = pcall(daemon.open_android, daemon, "update")
    if not called then return false, ok end
    return ok == true, detail
end

function App:patch_action_succeeded_from_db(op)
    if not ((op.is_patch or op.is_icon_pack) and op.asset and op.asset ~= "") then
        return false
    end
    local ok, data = self.client:list_packages(nil, false, nil, nil, PACKAGE_POLL_TIMEOUT)
    if not ok or type(data) ~= "table" then
        return false
    end
    local pkg = Models.find_package(data, op.id)
    local now_installed = Models.patch_file_installed(pkg, op.asset)
    if op.action == "uninstall" then
        return op.patch_was_installed and not now_installed
    end
    return now_installed
end

function App:recover_interrupted_plugin_action(op)
    if not op.is_plugin
        or not self.client
        or type(self.client.scan_installed_plugins) ~= "function" then
        return false
    end
    local scanned = self.client:scan_installed_plugins()
    if not scanned then return false end

    local ok, packages = self:load_packages(false, true)
    if not ok then return false end
    local pkg = Models.find_package(packages, op.id)
    return self:package_action_succeeded(op, pkg)
end

-- An operation id means the backend answers a cheap status request, so poll
-- it soon and then every second. Without one each poll reads the whole
-- package list, so keep the slower pace.
local function package_poll_delay(op, attempt)
    -- The desktop release can download in under a second. Sample the first
    -- five seconds more often, then resume the regular e-reader cadence.
    if op.on_update and op.action ~= "check" and attempt <= 25 then return 0.2 end
    if op.operation_id and Constants.PACKAGE_OPERATION_POLL_SECONDS then
        if attempt <= 1 and Constants.PACKAGE_OPERATION_FIRST_POLL_SECONDS then
            return Constants.PACKAGE_OPERATION_FIRST_POLL_SECONDS
        end
        return Constants.PACKAGE_OPERATION_POLL_SECONDS
    end
    return Constants.POLL_DELAY_SECONDS
end

function App:poll_package_action(op, attempt)
    UIManager:scheduleIn(package_poll_delay(op, attempt), function()
        local operation_status
        local detail
        local max_retries = op.operation_id
            and (Constants.PACKAGE_OPERATION_MAX_POLL_RETRIES or Constants.PACKAGE_ACTION_MAX_POLL_RETRIES)
            or Constants.PACKAGE_ACTION_MAX_POLL_RETRIES
        if op.check_deadline and socket.gettime() >= op.check_deadline then
            op.on_result(false, _("Could not connect to GitHub: update check timed out. Check your internet connection and try again."))
            return
        end
        if op.operation_id and type(self.client.package_operation) == "function" then
            local status_ok, status, status_code = self.client:package_operation(op.operation_id, PACKAGE_POLL_TIMEOUT)
            if status_ok and type(status) == "table" then
                operation_status = status.status
                if operation_status == "running" then
                    App.update_package_progress(self, op, status)
                elseif operation_status == "succeeded" and op.on_update then
                    -- Checks and staged downloads return a release to KOReader.
                    local update = status.update
                    if type(update) == "table" and type(update.version) == "string" and update.version ~= "" then
                        op.on_update(update)
                    else
                        op.on_result(false, _("Could not read GitHub release information."))
                    end
                    return
                end
                if operation_status == "cancelled" then
                    self.busy = false
                    op.cancelled = true
                    if op.on_result then
                        op.on_result(false, _("Cancelled."), op)
                    else
                        Modals.info_for(string.format(_("%s was cancelled."), op.name), Constants.PACKAGE_NOTICE_SECONDS)
                    end
                    return
                elseif operation_status == "failed" then
                    detail = status.error or _("Check the debug log for details.")
                elseif operation_status ~= "running" and operation_status ~= "succeeded" then
                    if attempt < max_retries then
                        self:poll_package_action(op, attempt + 1)
                        return
                    end
                    detail = _("Package operation status could not be checked. See Debug log.")
                end
            elseif status_code == 404 and op.on_update then
                -- A catalog refresh cannot recover a lost update result.
                detail = _("Package operation status could not be checked. See Debug log.")
            elseif status_code == 404 then
                -- Compatibility with a backend restart or an older backend.
                op.operation_id = nil
            elseif attempt < max_retries then
                self:poll_package_action(op, attempt + 1)
                return
            else
                detail = _("Package operation status could not be checked. See Debug log.")
            end
            if operation_status == "running" then
                if attempt < max_retries then
                    self:poll_package_action(op, attempt + 1)
                    return
                end
                detail = action_present(op.action) .. " " .. _("of") .. " " .. op.name .. _(" did not complete.\n\nCheck the debug log for details.")
            end
        end
        if not op.operation_id then
            detail = self:package_action_failure_detail(op)
        end
        if detail then
            self.busy = false
            if op.on_result then
                op.on_result(false, detail, op)
            else
                Modals.info_for(action_present(op.action) .. " " .. _("of") .. " " .. op.name .. " failed.\n\n" .. detail, Constants.PACKAGE_ERROR_NOTICE_SECONDS)
            end
            return
        end

        -- Force a fresh catalog read each tick: the session cache would mask the
        -- install/uninstall status change we're polling for. On success this also
        -- leaves state.packages holding the updated status for the list/detail view.
        local ok, packages = self:load_packages(false, true, PACKAGE_POLL_TIMEOUT)
        if not ok then
            if attempt >= max_retries then
                self.busy = false
                local message = _("Package operation status could not be checked. See Debug log.")
                if op.on_result then
                    op.on_result(false, message, op)
                else
                    Modals.info_for(message, Constants.PACKAGE_ERROR_NOTICE_SECONDS)
                end
                return
            end
            self:poll_package_action(op, attempt + 1)
            return
        end

        local pkg = Models.find_package(packages, op.id)
        local succeeded = operation_status == "succeeded" or self:package_action_succeeded(op, pkg)
        if not succeeded then
            succeeded = self:patch_action_succeeded_from_db(op)
        end
        if not succeeded and attempt >= max_retries then
            succeeded = self:recover_interrupted_plugin_action(op)
        end

        if succeeded then
            self.busy = false
            local done = action_done(op.action)
            local companion_ok, companion_detail = App.update_zenfm_android_companion(self, op, pkg)
            local companion_warning
            if not companion_ok then
                companion_warning = _("ZenFM plugin updated, but its Android companion updater could not start.")
                if companion_detail and tostring(companion_detail) ~= "" then
                    companion_warning = companion_warning .. "\n" .. tostring(companion_detail)
                end
            end
            if op.on_result then
                op.on_result(true, companion_warning, op)
                return
            end
            local finish = function()
                if op.prompt_restart then
                    local tail = _(" successfully.\n\nRestart KOReader to load the plugin.")
                    if op.is_patch or op.is_icon_pack or op.action == "uninstall" then
                        tail = _(" successfully.\n\nRestart KOReader to apply the change.")
                    end
                    if companion_warning then
                        tail = _(" successfully.\n\n") .. companion_warning
                            .. _("\n\nRestart KOReader to load the plugin.")
                    end
                    Modals.restart_koreader(op.name .. " " .. done .. tail, function(reopen_after_restart)
                        self:restart_koreader(reopen_after_restart)
                    end)
                else
                    local message = op.name .. " " .. done .. _(" successfully.")
                    if companion_warning then message = message .. "\n\n" .. companion_warning end
                    Modals.info_for(message, Constants.PACKAGE_NOTICE_SECONDS)
                end
                if op.on_done then op.on_done() end
            end
            if op.action == "uninstall" and type(op.settings_deleter) == "function" then
                Modals.plugin_settings_cleanup(op.name .. " " .. done .. _(" successfully.\n\nRemove plugin settings?"), function(remove_settings)
                    if remove_settings then
                        op.settings_deleter()
                    end
                    finish()
                end)
                return
            end
            if op.is_icon_pack and action_installs_package(op.action)
                and self:prompt_installed_icon_packs({ op }, finish) then return end
            finish()
        elseif attempt >= max_retries then
            self.busy = false
            detail = self:package_action_failure_detail(op)
            local message = action_present(op.action) .. " " .. _("of") .. " " .. op.name .. " did not complete."
            if detail then
                message = message .. "\n\n" .. detail
            else
                message = action_present(op.action) .. " " .. _("of") .. " " .. op.name .. _(" did not complete.\n\nCheck the debug log for details.")
            end
            if op.on_result then
                op.on_result(false, message, op)
            else
                Modals.info_for(message, Constants.PACKAGE_ERROR_NOTICE_SECONDS)
            end
        else
            self:poll_package_action(op, attempt + 1)
        end
    end)
end

-- Names the repositories a refresh response reports as unavailable, then on
-- lines of their own the reasons the backend gave, each said once: with no
-- network, every repository fails for the same one. A repository with no
-- reason is named with the HTTP status its server answered, if any, e.g.
-- "ReaderBackdrop (HTTP 403)"; a reason already gives it.
local function unavailable_sources(response)
    local names, reasons, seen = {}, {}, {}
    local failed = type(response) == "table" and response.failed
    for _i, source in ipairs(type(failed) == "table" and failed or {}) do
        if type(source) == "table" and source.name then
            local name = tostring(source.name)
            local reason = Util.trim(tostring(source.message or ""))
            if reason == "" and tonumber(source.status) then
                name = name .. " (HTTP " .. tostring(source.status) .. ")"
            end
            names[#names + 1] = name
            if reason ~= "" and not seen[reason] then
                seen[reason] = true
                reasons[#reasons + 1] = reason
            end
        end
    end
    if #names == 0 then return "" end
    if #reasons == 0 then return table.concat(names, ", ") end
    return table.concat(names, ", ") .. "\n" .. table.concat(reasons, "\n")
end

local function finish_repo_refresh(self, ok, result, on_success)
    if not ok then
        local message = _("Refresh failed")
        local sources = unavailable_sources(result)
        if sources ~= "" then
            message = message .. "\n" .. _("Could not refresh repositories: ") .. sources
        else
            local detail = type(result) == "table" and result.error or result
            if type(detail) == "string" and detail ~= "" then
                message = message .. "\n" .. detail
            end
        end
        Modals.info_for(message, Constants.PACKAGE_ERROR_NOTICE_SECONDS)
        return
    end

    self.state.readme_cache = {}
    self.state.release_notes_cache = {}
    self.state.readerbackdrop = new_readerbackdrop_state()
    self.image_files = {}
    Images.invalidate_cache()
    local found, packages = self:load_packages(false, true)
    self:load_repos(true)
    self:reload_current_page()
    local message = found and string.format(_("Updated: %d packages"), #packages) or _("Packages updated")
    local seconds = Constants.PACKAGE_NOTICE_SECONDS
    -- An unavailable source does not stop the others from updating: name it.
    local failed = unavailable_sources(result)
    if failed ~= "" then
        message = message .. "\n" .. _("Could not refresh repositories: ") .. failed
        seconds = Constants.PACKAGE_ERROR_NOTICE_SECONDS
    end
    Modals.info_for(message, seconds)
    if on_success then on_success() end
end

function App:refresh_repos(on_success)
    if self.manual_repo_refresh then return end
    local started, error_message = self.client:refresh_repos(true)
    if not started then
        finish_repo_refresh(self, false, error_message)
        return
    end

    local status = Modals.status(_("Refreshing repositories..."))
    local refresh = { status = status }
    self.manual_repo_refresh = refresh
    local function finish(ok, result)
        self.manual_repo_refresh = nil
        Modals.close_status(status)
        finish_repo_refresh(self, ok, result, on_success)
    end
    local function poll(attempt)
        if self.manual_repo_refresh ~= refresh then return end
        local ok, result = self.client:repo_refresh_status()
        if ok and type(result) == "table" and result.refreshing == false then
            finish(result.ok == true, result)
        elseif attempt < 300 then
            UIManager:scheduleIn(1, function() poll(attempt + 1) end)
        else
            finish(false, not ok and result or _("Timed out waiting for the repository refresh."))
        end
    end
    UIManager:scheduleIn(1, function() poll(1) end)
end

function App:scan_installed_plugins()
    Modals.status(_("Scanning installed plugins..."))
    local ok, data = self.client:scan_installed_plugins()
    Modals.close_status()
    if not ok then
        Modals.info(_("Plugin scan failed: ") .. tostring(data))
        return
    end

    self.state.packages = {}
    self:load_packages(false, true)
    if self.state.page == "settings" then
        self.settings_requires_reload = true
        self:refresh()
    else
        self:reload_current_page()
    end
    Modals.info_for(string.format(_("Found %d installed plugins"), tonumber(data.scanned) or tonumber(data.matched) or 0), Constants.PACKAGE_NOTICE_SECONDS)
end

-- Shows why a tap did nothing while a package action runs in the background.
local function busy_notice(app)
    if not app.busy and not (app.state and app.state.queue_running) then return false end
    Modals.notice(_("Wait for the current action to finish."))
    return true
end

function App:install_to_kindle_homepage()
    if busy_notice(self) then return end
    Modals.confirm(
        _("Download and copy the latest standalone ZenPM release to the Kindle homepage? This adds a ZenPM scriptlet (book) to the Kindle Home/Library"),
        _("Install"),
        function() self:apply_kindle_homepage_install() end,
        true
    )
end

function App:apply_kindle_homepage_install()
    if busy_notice(self) then return end
    if NetworkMgr:willRerunWhenConnected(function()
        self:apply_kindle_homepage_install()
    end) then return end
    self.busy = true
    local status = Modals.status(_("Copying ZenPM to Kindle homepage..."))
    UIManager:forceRePaint()
    -- The installer starts and waits for Kindle setup commands of its own.
    -- Running it in another subprocess can leave KOReader waiting for the
    -- child-result handoff even after the installation has completed.
    self:run_update_task(function()
        return pcall(Updater.install_kindle_standalone, Updater, self.daemon, self.state.beta_updates, true)
    end, status, function(completed, called, ok, result)
        self.busy = false
        Modals.close_status()
        if not completed then
            Modals.info(_("Kindle homepage installation was cancelled."))
            return
        end
        if not called then
            Modals.info(_("Kindle homepage installation failed: ") .. tostring(ok))
            return
        end
        if not ok then
            Modals.info(_("Kindle homepage installation failed: ") .. tostring(result))
            return
        end
        Modals.info(_("ZenPM v") .. tostring(result) .. _(" was copied to the Kindle homepage."))
    end, true)
end

function App:toggle_filter_installable()
    self.state.filter_installable = not self.state.filter_installable
    App.save_setting("filter_installable", self.state.filter_installable)
    self.state.packages = {}
    if self.state.page == "settings" or self.state.page == "advanced_settings" then
        self.settings_requires_reload = true
        self:refresh()
        return
    end
    self:reload_current_page()
end

function App:toggle_advanced()
    self.state.advanced = not self.state.advanced
    App.save_setting("advanced_queue", self.state.advanced)
end

function App:toggle_direct_github()
    self.state.direct_github = not self.state.direct_github
    App.save_setting("direct_github", self.state.direct_github)
end

local function clean_github_token(value)
    value = Util.trim(tostring(value or ""))
    if value == "" or #value > 4096 or value:find("%s") then return nil end
    return value
end

function App:github_token()
    local file = io.open(self.daemon:state_home() .. "/github_token.txt", "rb")
    if not file then return "" end
    local value = file:read(4098)
    file:close()
    return clean_github_token(value) or ""
end

function App:write_github_token(value)
    local path = self.daemon:state_home() .. "/github_token.txt"
    local stage = path .. ".zen-write"
    local file, err = io.open(stage, "wb")
    if not file then return false, err end
    local wrote, write_err = file:write(value == "" and "" or value .. "\n")
    local closed, close_err = file:close()
    if not wrote or not closed
        or (not self.daemon:is_pocketbook() and os.execute("chmod 600 " .. Util.sh_quote(stage)) ~= 0) then
        os.remove(stage)
        return false, write_err or close_err or _("Could not secure the GitHub token file.")
    end
    local renamed, rename_err = os.rename(stage, path)
    if not renamed then os.remove(stage) end
    return renamed ~= nil, rename_err
end

function App:prompt_github_token()
    Modals.input(
        _("GitHub token"), self:github_token(), _("github_pat_..."), _("Save"),
        function(value)
            value = clean_github_token(value)
            if not value then
                Modals.info(_("Enter a valid GitHub token without spaces."))
                return
            end
            local ok, err = self:write_github_token(value)
            if not ok then Modals.info(_("Could not save GitHub token: ") .. tostring(err)) end
        end,
        function()
            local ok, err = self:write_github_token("")
            if not ok then Modals.info(_("Could not clear GitHub token: ") .. tostring(err)) end
        end,
        {
            description = _("Stored locally as plain text and used only for GitHub API requests."),
            text_type = "password",
        }
    )
end

function App:show_advanced_settings()
    self.state.page = "advanced_settings"
    self:reset_scroll("advanced_settings")
    self:clear_status()
    self:refresh()
end

function App:show_updates_settings()
    self.state.page = "updates_settings"
    self:reset_scroll("updates_settings")
    self:clear_status()
    self:refresh()
end

function App:show_about()
    self.state.page = "about_settings"
    self:reset_scroll("about_settings")
    self:clear_status()
    self:refresh()
end

function App:toggle_manual_version_picker()
    self.state.manual_version_picker = not self.state.manual_version_picker
    App.save_setting("manual_version_picker", self.state.manual_version_picker)
end

function App:toggle_show_all_builds()
    self.state.show_all_builds = not self.state.show_all_builds
    App.save_setting("show_all_builds", self.state.show_all_builds)
end

function App:toggle_beta_updates()
    self.state.beta_updates = not self.state.beta_updates
    App.save_setting("beta_updates", self.state.beta_updates)
end

function App:toggle_alpha_updates()
    if not self.state.alpha_updates_unlocked then return end
    self.state.alpha_updates = not self.state.alpha_updates
    App.save_setting("alpha_updates", self.state.alpha_updates)
    self.state.packages = {}
    self.settings_requires_reload = true
end

function App:tap_update_version()
    if self.state.alpha_updates_unlocked then return false end
    self.state.update_version_taps = (self.state.update_version_taps or 0) + 1
    if self.state.update_version_taps < 10 then return false end
    self.state.alpha_updates_unlocked = true
    App.save_setting("alpha_updates_unlocked", true)
    return true
end

function App:kindle_scriptlets_available()
    return self.daemon:detect_platform() == "kindle"
end

function App:toggle_kindle_scriptlets()
    if not self:kindle_scriptlets_available() or busy_notice(self) then return end
    self.busy = true
    Modals.status(_("Updating Kindle Scriptlets..."))
    local enabled = not self.state.show_kindle_scriptlets
    local ok, repos_or_error = self.client:list_repos()
    local repo_entry
    if ok then
        repo_entry = Util.table_find(repos_or_error, function(repo)
            return repo.name == Constants.REPO_KINDLEFORGE_NAME
                or tostring(repo.url or ""):gsub("/+$", "") == Constants.REPO_KINDLEFORGE_URL
        end)
        if enabled and not repo_entry then
            ok, repos_or_error = self.client:add_repo(
                Constants.REPO_KINDLEFORGE_NAME, Constants.REPO_KINDLEFORGE_URL)
        elseif not enabled and repo_entry then
            ok, repos_or_error = self.client:remove_repo(repo_entry.name)
        end
    end
    if not ok then
        self.busy = false
        Modals.close_status()
        Modals.info(_("Could not update Kindle Scriptlets: ") .. tostring(repos_or_error))
        return
    end

    self.state.show_kindle_scriptlets = enabled
    App.save_setting("show_kindle_scriptlets", enabled)
    self.state.packages = {}
    self.state.repos = {}
    if not enabled then
        self.state.filters.installed = ""
        if self.state.current_category
                and self.state.current_category.id == Constants.KINDLE_SCRIPTLETS_CATEGORY.id then
            self.state.current_category = nil
            if self.settings_origin and self.settings_origin.page == "category_details" then
                self.settings_origin.page = "categories"
                self.settings_origin.active_tab = "categories"
            end
        end
    end

    local refreshed, refresh_error, _code, failure = self.client:refresh_repos()
    self.busy = false
    Modals.close_status()
    if refreshed then
        self.state.readme_cache = {}
        self.image_files = {}
        Images.invalidate_cache()
    end
    -- A refresh that succeeds can still have left a source out, KindleForge
    -- included: its response names the ones that failed.
    local sources = unavailable_sources(refreshed and refresh_error or failure)
    if not refreshed or sources ~= "" then
        Modals.info(_("Could not refresh repositories: ") .. (sources ~= "" and sources or tostring(refresh_error)))
    end
    if self.state.page == "settings" then
        self.settings_requires_reload = true
        self:refresh()
    else
        self:reload_current_page()
    end
end

function App:toggle_readme_images()
    self.state.show_readme_images = not self.state.show_readme_images
    App.save_setting("show_readme_images", self.state.show_readme_images)
    if not self.state.show_readme_images then
        self.readme_image_queue = {}
        self.readme_image_pending = {}
    end
    self:refresh()
end

function App:prompt_base_font_size()
    local SpinWidget = require("ui/widget/spinwidget")
    UIManager:show(SpinWidget:new{
        title_text = _("ZenPM font size"),
        value = self.state.base_font_size,
        value_min = Theme.MIN_BASE_FONT_SIZE,
        value_max = Theme.MAX_BASE_FONT_SIZE,
        value_step = 1,
        value_hold_step = 2,
        callback = function(spin)
            self.state.base_font_size = Theme.set_base_font_size(spin.value)
            App.save_setting("base_font_size", self.state.base_font_size)
            self:refresh()
        end,
    })
end

function App:show_actions(anchor)
    Modals.actions(_("ZenPM"), {
        {
            text = _("Refresh"),
            icon = "refresh",
            callback = function() self:refresh_repos() end,
        },
        {
            text = _("Sources"),
            icon = "sources",
            callback = function() self:show_sources() end,
        },
        {
            text = _("Report a Bug"),
            icon = "settings_bug",
            callback = function() BugReporter:show(self) end,
        },
        {
            text = _("Settings"),
            icon = "settings",
            callback = function() self:show_settings() end,
        },
        {
            text = _("Quit"),
            icon = "uninstall",
            callback = function() self:quit() end,
        },
    }, {
        align = "left",
        anchor = anchor,
        anchor_right = true,
        compact = true,
        compact_min_width = 220,
        show_cancel = false,
        title_icon = Images.asset("zenpm.svg"),
    })
end

function App:show_settings()
    if self.state.page ~= "settings" and self.state.page ~= "advanced_settings"
            and self.state.page ~= "updates_settings" and self.state.page ~= "about_settings" then
        self.settings_origin = {
            page = self.state.page,
            active_tab = self.state.active_tab,
        }
        self.settings_requires_reload = false
    end
    self.state.page = "settings"
    self:reset_scroll("settings")
    self:clear_status()
    self:refresh()
end

function App:close_settings()
    local origin = self.settings_origin or {}
    local reload = self.settings_requires_reload
    self.settings_origin = nil
    self.settings_requires_reload = nil
    self.state.page = origin.page or "home"
    self.state.active_tab = origin.active_tab or self.state.page
    if reload then
        self:reload_current_page()
        return
    end
    self:refresh()
end

function App:current_version()
    local version = self.daemon:installed_backend_version()
    if version == "" then
        version = self.version or "?"
    end
    return tostring(version):gsub("^v", "")
end

local function poll_zenpm_update(app, op, started, response)
    if not started then return op.on_result(false, response) end
    if type(response) ~= "table" or not response.operation_id then
        return op.on_result(false, _("Package operation status could not be checked. See Debug log."))
    end
    op.operation_id = response.operation_id
    app:poll_package_action(op, 1)
end

function App:start_update()
    if busy_notice(self) then return end
    if NetworkMgr:willRerunWhenConnected(function()
        self:start_update()
    end) then return end
    self.busy = true
    local op = { name = _("ZenPM"), action = "check", check_deadline = socket.gettime() + 30 }
    App.set_package_progress(self, op)
    op.on_result = function(ok, result)
        self.busy = false
        App.clear_package_progress(self)
        if op.cancelled then
            Modals.info(_("Update check was cancelled."))
        elseif not ok or not result then
            local detail = result or _("Could not read GitHub release information.")
            log_update_failure(self, detail)
            Modals.info(_("Update failed: ") .. tostring(detail))
        elseif result == "up_to_date" then
            Modals.info(_("ZenPM is up to date."))
        else
            Modals.confirm(
                _("ZenPM update v") .. tostring(result) .. _(" is available. Update now?"),
                _("Update"),
                function() self:apply_update() end,
                true
            )
        end
    end
    op.on_update = function(update)
        op.on_result(Updater:check_version(self.daemon, update.version))
    end

    local started, response, code = self.client:check_zenpm_update(Updater:target(self.daemon), self.state.beta_updates)
    if not started and code == 404 then
        -- Older backends only support a local check.
        UIManager:forceRePaint()
        return self:run_update_task(function()
            return pcall(Updater.check, Updater, self.daemon, self.state.beta_updates, true)
        end, {}, function(completed, called, ok, result)
            op.cancelled = not completed
            if not called then return op.on_result(false, ok) end
            op.on_result(ok, result)
        end, false, 30)
    end
    poll_zenpm_update(self, op, started, response)
end

function App:apply_update(release_tag, on_result)
    if type(release_tag) == "function" then
        on_result = release_tag
        release_tag = nil
    end
    if NetworkMgr:willRerunWhenConnected(function()
        self:apply_update(release_tag, on_result)
    end) then return end
    local ready, prepare_err = App.close_book_before_update(self)
    if not ready then
        local message = _("Update failed: ") .. tostring(prepare_err)
        log_update_failure(self, prepare_err)
        if on_result then on_result(false, message) else Modals.info(message) end
        return
    end
    local companion_update_started = false
    if self.daemon:is_android() then
        local started, err = self.daemon:request_android_update(self.state.beta_updates)
        if not started then
            local message = _("Companion update failed to start: ") .. tostring(err)
            log_update_failure(self, message)
            if on_result then
                on_result(false, message)
            else
                Modals.info(message)
            end
            return
        end
        companion_update_started = true
    end
    self.busy = true
    local batch = self.active_batch
    local entry = batch and batch.operations[batch.index]
    local op = {
        id = entry and entry.id or "zenpm-koreader",
        name = entry and entry.name or _("ZenPM"),
        action = release_tag and "reinstall" or "update",
    }
    -- A reinstall has already removed the old plugin.
    App.set_package_progress(self, op, batch, release_tag ~= nil)

    local function finish(ok, result)
        self.busy = false
        if not batch then
            App.clear_package_progress(self)
            if not ok or result == "up_to_date" then App.stop_backend_if_idle(self) end
        end
        if not ok then
            local message
            if op.cancelled then
                message = _("Update was cancelled.")
            else
                result = result or _("The updater exited without returning a result. Check the debug log for details.")
                message = _("Update failed: ") .. tostring(result)
                log_update_failure(self, result)
            end
            if on_result then on_result(false, message, op.cancelled) else Modals.info(message) end
            return
        end
        if result == "up_to_date" then
            if on_result then
                on_result(true)
                return
            end
            if companion_update_started then
                Modals.info(_("ZenPM Companion is checking for an update."))
            else
                Modals.info(_("ZenPM is up to date."))
            end
            return
        end

        -- The next startup copies the new bundled backend; stop the old one
        -- now so it cannot be reused after KOReader restarts.
        if self.client and self.client.scan_installed_plugins then
            -- Record the replacement while this backend is still running so
            -- the Installed page immediately reflects the new ZenPM version.
            self.client:scan_installed_plugins()
        end
        self.daemon:stop_standalone_backend()
        self.backend_ready = false
        -- Start the new bundled backend now. KOReader still needs a restart to
        -- load the replaced plugin code, but About can immediately report the
        -- version that was just installed.
        if self.stop_backend_when_idle then
            self.stop_backend_when_idle = nil
        else
            self:start_backend_then_reload()
        end
        if not batch then App.stop_backend_if_idle(self) end
        if on_result then
            on_result(true, result)
            return
        end
        Modals.restart_koreader(
            _("ZenPM updated to v") .. tostring(result) .. _(".\n\nRestart KOReader to use the new version."),
            function(reopen_after_restart) self:restart_koreader(reopen_after_restart) end)
    end

    local function install(update)
        -- Trapper attaches its dismiss callback to this private table. A tap
        -- while browsing must never interrupt the plugin directory swap.
        self.state.package_progress.no_cancel = true
        op.cancel_requested = nil
        App.update_package_progress(self, op, { stage = update and "installing" or "downloading" })
        UIManager:forceRePaint()
        -- Only Android's in-process fallback can repaint from a Lua sink.
        local function legacy_progress(stage, done, total)
            local previous = self.package_progress_key
            App.update_package_progress(self, op, { stage = stage, bytes_done = done, bytes_total = total })
            if previous ~= self.package_progress_key then UIManager:forceRePaint() end
        end
        self:run_update_task(function()
            if update then
                return pcall(Updater.install_download, Updater, self.daemon, update)
            end
            local progress = self.daemon:is_android() and legacy_progress or nil
            if release_tag then
                return pcall(Updater.reinstall, Updater, self.daemon, release_tag, self.state.beta_updates, true, progress)
            end
            return pcall(Updater.update, Updater, self.daemon, self.state.beta_updates, true, progress)
        end, {}, function(completed, called, ok, result)
            if not completed then op.cancelled = true end
            if not completed or not called then return finish(false, ok) end
            finish(ok, result)
        end)
    end

    local started, response, code = self.client:download_zenpm_update(
        Updater:target(self.daemon), self.daemon:plugin_version(), release_tag, self.state.beta_updates)
    if not started and code == 404 then
        -- An older companion may still be running during its own update.
        return install(nil)
    end
    op.on_result = finish
    op.on_update = function(update)
        if update.version == "up_to_date" then return finish(true, update.version) end
        install(update)
    end
    poll_zenpm_update(self, op, started, response)
end

function App:image_summary(pkg)
    if not pkg then return _("None") end
    if type(pkg.images) == "table" and #pkg.images > 0 then
        return table.concat(pkg.images, ", ")
    end
    if pkg.image_url and pkg.image_url ~= "" then
        return pkg.image_url
    end
    return _("None")
end

return App
