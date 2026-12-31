local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. package.path

local settings = {}
local modal_message
local modal_seconds
local restart_message
local restart_callback
local restart_actions = {}
local status_message
local status_close_count = 0
local queued_ticks
local modal_title
local modal_rows
local modal_options
local plugin_settings_prompt
local package_modify_callbacks
local ignore_updates_prompt
local updater_reinstall_requests = 0
local logged_warnings = {}
local network_connected = true
local network_retry_callback
local browser_url
local device_supports_screensaver = true
package.preload["apps/reader/readerui"] = function() return {} end
package.preload["apps/filemanager/filemanager"] = function() return {} end
package.preload["socket"] = function() return {} end
package.preload["ui/event"] = function()
    return { new = function(_i, name) return name end }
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
package.preload["ui/uimanager"] = function()
    return {
        show = function() end,
        nextTick = function(_i, callback)
            if queued_ticks then
                table.insert(queued_ticks, callback)
            else
                callback()
            end
        end,
        scheduleIn = function(_i, _j, callback) callback() end,
        forceRePaint = function() table.insert(restart_actions, "paint") end,
        broadcastEvent = function(_i, event) table.insert(restart_actions, event) end,
    }
end
package.preload["gettext"] = function() return function(value) return value end end
package.preload["logger"] = function()
    return {
        warn = function(message) table.insert(logged_warnings, message) end,
    }
end
package.preload["device"] = function()
    return {
        screen = { getWidth = function() return 600 end, getHeight = function() return 800 end },
        supportsScreensaver = function() return device_supports_screensaver end,
        canOpenLink = function() return true end,
        openLink = function(_i, url) browser_url = url end,
    }
end
package.preload["ui/widget/qrmessage"] = function()
    return { new = function(_i, options) return options end }
end
package.preload["ui/app_view"] = function() return {} end
package.preload["bugreporter"] = function() return {} end
package.preload["zenpm_constants"] = function()
    return {
        PLUGIN_DIR = root,
        PACKAGE_ERROR_NOTICE_SECONDS = 1,
        MAX_POLL_RETRIES = 20,
        POLL_DELAY_SECONDS = 0.1,
        PACKAGE_ACTION_MAX_POLL_RETRIES = 20,
        ANDROID_BACKEND_HEALTH_INTERVAL_SECONDS = 60,
        REPO_KINDLEFORGE_NAME = "KindleForge",
        REPO_KINDLEFORGE_URL = "https://kf.penguins184.xyz",
        REPO_READERBACKDROP_NAME = "ReaderBackdrop",
        REPO_READERBACKDROP_URL = "https://www.readerbackdrop.com",
        KINDLE_SCRIPTLETS_CATEGORY = { id = "kindle-scriptlets" },
        CATEGORIES = {
            { id = "fonts", label = "Fonts" },
            { id = "screensavers", label = "Screensavers", icon = "screensaver.svg" },
            { id = "wallpapers", label = "Wallpapers", icon = "wallpaper.svg" },
        },
    }
end
package.preload["daemon"] = function()
    return { new = function() return {} end, state_home = function() return "/tmp" end }
end
package.preload["i18n"] = function() return {} end
package.preload["ui/images"] = function()
    return {
        asset = function(name) return "assets/" .. name end,
        category_icon = function(category) return "assets/" .. tostring(category) .. ".svg" end,
        package_icon = function(pkg) return pkg.icon_url end,
        package_fallback = function() return "assets/packages.svg" end,
        is_failed = function() return false end,
        invalidate_cache = function() end,
    }
end
package.preload["ui/modals"] = function()
    return {
        info = function(message) modal_message = message end,
        info_for = function(message, seconds)
            modal_message = message
            modal_seconds = seconds
        end,
        notice = function(message) modal_message = message end,
        restart_koreader = function(message, callback)
            restart_message = message
            restart_callback = callback
        end,
        status = function(message) status_message = message end,
        close_status = function() status_close_count = status_close_count + 1 end,
        search = function(title) modal_title = title end,
        confirm = function() end,
        actions = function(title, rows, options)
            modal_title = title
            modal_rows = rows
            modal_options = options
        end,
        package_modify = function(_i, callbacks)
            package_modify_callbacks = callbacks
        end,
        ignore_updates = function(pkg, ignore_all_callback, ignore_version_callback)
            ignore_updates_prompt = {
                pkg = pkg,
                ignore_all_callback = ignore_all_callback,
                ignore_version_callback = ignore_version_callback,
            }
        end,
        plugin_settings_cleanup = function(message, callback)
            plugin_settings_prompt = message
            callback(true)
        end,
    }
end
package.preload["models"] = function()
    local models = dofile(root .. "/models.lua")
    return {
        sort_packages = models.sort_packages,
        filter_packages = models.filter_packages,
        filter_categories = models.filter_categories,
        installed_packages = models.installed_packages,
        installed_icon_pack_item = models.installed_icon_pack_item,
        visible_installed_packages = models.visible_installed_packages,
        filter_packages_by_category = models.filter_packages_by_category,
        packages_in_category = models.packages_in_category,
        package_in_category = models.package_in_category,
        filter_packages_by_tag = models.filter_packages_by_tag,
        has_release_notes = function(pkg, allow_prerelease)
            if allow_prerelease and pkg.prerelease_notes_url then return true end
            return pkg.release_notes_url ~= nil
        end,
        has_readme = function(pkg) return pkg and pkg.readme_url ~= nil end,
        release_notes_url = function(pkg, allow_prerelease)
            if allow_prerelease and pkg.prerelease_notes_url then return pkg.prerelease_notes_url end
            return pkg.release_notes_url
        end,
        is_patch_package = function(pkg) return pkg and pkg.is_patch == true end,
        is_icon_pack_package = models.is_icon_pack_package,
        asset_details_tab = models.asset_details_tab,
        patch_file_installed = models.patch_file_installed,
        is_installed_patch_item = function() return false end,
        is_unmanaged_patch = function() return false end,
        is_font_package = function(pkg) return pkg and pkg.category == "fonts" end,
        is_image_asset_package = models.is_image_asset_package,
        image_category_unavailable = models.image_category_unavailable,
        is_direct_asset_package = models.is_direct_asset_package,
        has_version_history = function(pkg) return pkg and pkg.versions_url ~= nil end,
        find_package = function(packages, id)
            for _i, pkg in ipairs(packages or {}) do
                if pkg.id == id then return pkg end
            end
        end,
        package_display_name = function(pkg, fallback)
            return pkg and (pkg.name or pkg.id) or fallback
        end,
        package_assets = function(pkg) return pkg and pkg.assets or {} end,
        category_for_id = function(id)
            if id == "fonts" then return { id = "fonts", label = "Fonts" } end
            if id == "screensavers" then return { id = id, label = "Screensavers" } end
            if id == "wallpapers" then return { id = id, label = "Wallpapers" } end
            return nil
        end,
        category_cards = function()
            return {
                { id = "fonts", label = "Fonts", count = 2 },
                { id = "games", label = "Games", count = 0 },
                { id = "screensavers", label = "Screensavers", count = 0 },
                { id = "wallpapers", label = "Wallpapers", count = 1 },
            }
        end,
        category_label = function(category) return category.label end,
        filter_kindle_scriptlets = function(packages, show)
            if show then return packages end
            local visible = {}
            for _i, pkg in ipairs(packages or {}) do
                local kindle = false
                for _j, platform in ipairs(pkg.platforms or {}) do
                    kindle = kindle or platform == "kindle" or platform == "kindleforge"
                end
                if pkg.repo ~= "KindleForge" and not kindle then
                    table.insert(visible, pkg)
                end
            end
            return visible
        end,
    }
end
package.preload["ui/theme"] = function()
    return {
        get_base_font_size = function() return 20 end,
        normalize_base_font_size = function(value) return value end,
        set_base_font_size = function() end,
    }
end
local updater_stub = {
    target = function() return "linux" end,
    check_version = function(_i, daemon, version)
        assert(version == "1.7.5")
        return true, daemon:plugin_version() == version and "up_to_date" or version
    end,
    install_download = function(_i, _j, update)
        assert(update.archive == "zenpm-update-123.zip")
        return true, update.version
    end,
    update = function()
        return true, "1.2.4-beta3"
    end,
    install_kindle_standalone = function(_i, _j, allow_prerelease, force_refresh)
        assert(not allow_prerelease)
        assert(force_refresh)
        return true, "1.3.0"
    end,
    reinstall = function(_i, _j, tag, allow_prerelease, force_refresh)
        updater_reinstall_requests = updater_reinstall_requests + 1
        assert(tag == "v1.2.3")
        assert(allow_prerelease)
        assert(force_refresh)
        return true, "1.2.3"
    end,
}
-- Another plugin may have already claimed this generic module name.
package.loaded["updater"] = {}
package.preload["zenpm_util"] = function()
    return {
        split_lines = dofile(root .. "/zenpm_util.lua").split_lines,
        sh_quote = dofile(root .. "/zenpm_util.lua").sh_quote,
        trim = function(value)
            return tostring(value or ""):match("^%s*(.-)%s*$")
        end,
        table_find = function(list, predicate)
            for index, item in ipairs(list or {}) do
                if predicate(item, index) then return item, index end
            end
        end,
    }
end
local local_plugin_cleanup_calls = 0
package.preload["pluginloader"] = function()
    return {
        loaded_plugins = {
            {
                path = "/tmp/local-plugin.koplugin",
                deletePluginSettings = function()
                    local_plugin_cleanup_calls = local_plugin_cleanup_calls + 1
                end,
            },
        },
    }
end
package.preload["luasettings"] = function()
    return {
        open = function()
            return {
                readSetting = function(_i, key) return settings[key] end,
                saveSetting = function(_i, key, value) settings[key] = value end,
                flush = function() end,
            }
        end,
    }
end

local original_dofile = dofile
local updater_dofile_loads = 0
dofile = function(path)
    if path == root .. "/client.lua" then return { new = function() return {} end } end
    if path == root .. "/updater.lua" then
        updater_dofile_loads = updater_dofile_loads + 1
        return updater_stub
    end
    return original_dofile(path)
end
local App = require("app")

do
    local home = os.tmpname()
    os.remove(home)
    assert(os.execute("mkdir " .. require("zenpm_util").sh_quote(home)) == 0)
    local pocketbook = true
    local token_app = { daemon = {
        state_home = function() return home end,
        is_pocketbook = function() return pocketbook end,
    } }
    local execute = os.execute
    local chmod_calls, chmod_result = 0, 1
    os.execute = function(command)
        assert(command:find("chmod 600 ", 1, true) == 1)
        chmod_calls = chmod_calls + 1
        return chmod_result
    end
    assert(App.write_github_token(token_app, "test-token"))
    assert(App.github_token(token_app) == "test-token")
    assert(chmod_calls == 0)
    pocketbook = false
    assert(not App.write_github_token(token_app, "replacement-token"))
    assert(App.github_token(token_app) == "test-token")
    assert(chmod_calls == 1)
    chmod_result = 0
    assert(App.write_github_token(token_app, "replacement-token"))
    assert(App.github_token(token_app) == "replacement-token")
    assert(chmod_calls == 2)
    pocketbook = true
    assert(App.write_github_token(token_app, ""))
    assert(App.github_token(token_app) == "")
    assert(chmod_calls == 2)
    os.execute = execute
    os.remove(home .. "/github_token.txt")
    os.execute("rmdir " .. require("zenpm_util").sh_quote(home))
end
dofile = original_dofile
assert(updater_dofile_loads == 1)

do
    local loaded, refreshes = {}, 0
    local image_app = setmetatable({
        state = { show_readme_images = true },
        readme_image_queue = { "one", "two" },
        readme_image_pending = { one = true, two = true },
        readme_image_loading = true,
        image_file_for = function(_i, value) table.insert(loaded, value) end,
        refresh = function() refreshes = refreshes + 1 end,
    }, { __index = App })
    image_app:load_next_readme_image()
    assert(table.concat(loaded, ",") == "one,two")
    assert(refreshes == 1)
    assert(not image_app.readme_image_loading)
end

do
    local loaded, refreshes = {}, 0
    local image_app = setmetatable({
        state = {},
        package_image_queue = {},
        package_image_pending = {},
        package_image_loading = false,
        cached_image_file = function() return nil, false end,
        image_file_for = function(_i, value)
            table.insert(loaded, value)
            if #loaded > 1 then return "wallpaper.jpg" end
        end,
        refresh = function() refreshes = refreshes + 1 end,
    }, { __index = App })
    queued_ticks = {}
    local file, is_icon = image_app:package_icon_file({
        category = "wallpapers",
        icon_url = "https://example.test/wallpaper.jpg",
    })
    assert(file == "assets/wallpapers.svg" and is_icon == true)
    assert(#loaded == 0 and #queued_ticks == 1)
    image_app:begin_package_image_render()
    queued_ticks[1]()
    assert(#loaded == 0 and not image_app.package_image_loading)
    queued_ticks = {}
    image_app:package_icon_file({
        category = "wallpapers",
        icon_url = "https://example.test/wallpaper.jpg",
    })
    queued_ticks[1]()
    queued_ticks = nil
    assert(table.concat(loaded, ",") == "https://example.test/wallpaper.jpg,https://example.test/wallpaper.jpg")
    assert(refreshes == 1 and not image_app.package_image_loading)

    image_app.state.show_readme_images = false
    for _i, category in ipairs({ "screensavers", "wallpapers" }) do
        local image_asset = { category = category, icon_url = "https://example.test/preview.jpg" }
        local preview, preview_is_icon = image_app:package_icon_file(image_asset)
        assert(preview == "assets/" .. category .. ".svg" and preview_is_icon and #loaded == 2)
        assert(image_app:package_featured_file(image_asset) == preview and #loaded == 2)
    end
end

-- Updating from the reader must save the book before touching plugin files,
-- retain ZenPM above the file browser, and reconnect the stopped backend.
do
    local ReaderUI = require("apps/reader/readerui")
    local FileManager = require("apps/filemanager/filemanager")
    local UIManager = require("ui/uimanager")
    local old_show, old_close = UIManager.show, UIManager.close
    local events, reconnect_ok, result
    local reader_menu = { exitOrRestart = function() end }
    local original_exit = reader_menu.exitOrRestart
    local browser_plugin = { ui = { menu = { exitOrRestart = function() end } } }
    local app = setmetatable({
        view = {},
        state = { beta_updates = false },
        daemon = {
            plugin_version = function() return "1.0" end,
            ensure = function()
                assert(ReaderUI.instance == nil)
                table.insert(events, "reconnect")
                return reconnect_ok, "backend unavailable"
            end,
            is_android = function() return false end,
        },
        client = {
            download_zenpm_update = function() return false, "missing", 404 end,
            package_action = function()
                assert(ReaderUI.instance == nil)
                table.insert(events, "install")
                return true
            end,
        },
        package_action_failure_stats = function() return 0 end,
        poll_package_action = function() end,
        run_update_task = function(_i, _j, _k, callback)
            table.insert(events, "self-update")
            callback(false)
        end,
    }, { __index = App })
    UIManager.close = function(_i, view)
        assert(view == app.view)
        table.insert(events, "hide")
    end
    UIManager.show = function(_i, view)
        assert(view == app.view and app.plugin == browser_plugin)
        table.insert(events, "show")
    end
    local function open_book()
        events, reconnect_ok, result = {}, true, nil
        app:restore_koreader_exit()
        app.plugin = { ui = { menu = reader_menu } }
        app:intercept_koreader_exit()
        ReaderUI.instance = {
            document = { file = "/books/test.epub" },
            onClose = function()
                assert(reader_menu.exitOrRestart == original_exit)
                assert(app.moving_to_file_manager)
                table.insert(events, "save and close")
                ReaderUI.instance = nil
            end,
            showFileManager = function(_i, file)
                assert(file == "/books/test.epub" and ReaderUI.instance == nil)
                FileManager.instance = { zenpm = browser_plugin }
            end,
        }
    end
    local pkg = { id = "reader-plugin", installed = true, platforms = { "koreader" } }
    local opts = { on_result = function(ok, detail) result = { ok, detail } end }

    open_book()
    app:run_package_action(pkg, "update", nil, nil, opts)
    assert(table.concat(events, ",") == "hide,save and close,show,reconnect,install")
    assert(app.backend_ready and app.exit_menu == browser_plugin.ui.menu)
    assert(not app.moving_to_file_manager)
    app:run_package_action(pkg, "update", nil, nil, opts)
    assert(events[6] == "install" and #events == 6) -- Already closed for the queue.

    open_book()
    app:apply_update(opts.on_result)
    assert(table.concat(events, ",") == "hide,save and close,show,reconnect,self-update")
    assert(result[1] == false and result[2] == "Update was cancelled.")

    open_book()
    reconnect_ok = false
    app:run_package_action(pkg, "update", nil, nil, opts)
    assert(table.concat(events, ",") == "hide,save and close,show,reconnect")
    assert(result[1] == false and not app.busy and not app.backend_ready)

    open_book()
    reconnect_ok = false
    app:apply_update(opts.on_result)
    assert(table.concat(events, ",") == "hide,save and close,show,reconnect")
    assert(result[1] == false and result[2] == "Update failed: backend unavailable")

    -- A book that cannot be closed fails the action; the app comes back, in
    -- the reader it never left, and is free for the next action.
    UIManager.show = function(_i, view)
        assert(view == app.view and app.plugin.ui.menu == reader_menu)
        table.insert(events, "show")
    end
    open_book()
    ReaderUI.instance.onClose = function() error("book save failed") end
    app:run_package_action(pkg, "update", nil, nil, opts)
    assert(table.concat(events, ",") == "hide,show" and not app.moving_to_file_manager)
    assert(result[1] == false and result[2]:find("book save failed", 1, true) and not app.busy)
    assert(reader_menu.exitOrRestart == app.exit_hook)

    open_book()
    ReaderUI.instance.onClose = function() error("book save failed") end
    app:apply_update(opts.on_result)
    assert(table.concat(events, ",") == "hide,show" and not app.busy)
    assert(result[1] == false and result[2]:find("book save failed", 1, true))
    app:restore_koreader_exit()
    ReaderUI.instance, FileManager.instance = nil, nil
    UIManager.show, UIManager.close = old_show, old_close
end

local reader_link_url
local wallabag_url
local pluginloader = require("pluginloader")
table.insert(pluginloader.loaded_plugins, {
    path = "/tmp/wallabag.koplugin",
    onAddWallabagArticle = function(_i, url) wallabag_url = url end,
})
App.open_external_link({
    plugin = { ui = { link = {
        onGoToExternalLink = function(_i, url) reader_link_url = url end,
    } } },
}, "https://example.com/fallback")
assert(reader_link_url == nil)
assert(modal_title == "https://example.com/fallback")
assert(#modal_rows == 3)
assert(modal_rows[1].text == "Show QR code" and modal_rows[1].icon == "qrcode")
assert(modal_rows[2].text == "Add to Wallabag" and modal_rows[2].icon == "wallabag")
assert(modal_rows[3].text == "Open in browser" and modal_rows[3].icon == "browser")
assert(modal_options.show_cancel == false and modal_options.align == "left")
modal_rows[2].callback()
modal_rows[3].callback()
assert(wallabag_url == "https://example.com/fallback")
assert(browser_url == "https://example.com/fallback")
table.remove(pluginloader.loaded_plugins)
App.open_external_link({ plugin = { ui = {} } }, "https://example.com/no-wallabag")
assert(#modal_rows == 2)
for _i, row in ipairs(modal_rows) do
    assert(row.text ~= "Add to Wallabag")
end

do (function()
    local UIManager = require("ui/uimanager")
    local old_show = UIManager.show
    local shown
    UIManager.show = function(_i, widget) shown = widget end
    assert(App.can_show_qr_code() == true)
    assert(App.show_qr_code({}, "https://github.com/o/home") == true)
    assert(shown.text == "https://github.com/o/home" and shown.width == 600 and shown.height == 800)
    shown = nil
    assert(App.show_qr_code({}, "") == false and shown == nil)
    assert(App.show_qr_code({}, nil) == false and shown == nil)
    modal_rows[1].callback()
    assert(shown.text == "https://example.com/no-wallabag", "external links reuse the shared QR helper")

    local saved = package.loaded["ui/widget/qrmessage"]
    local saved_preload = package.preload["ui/widget/qrmessage"]
    package.loaded["ui/widget/qrmessage"] = nil
    package.preload["ui/widget/qrmessage"] = function() error("no qr support") end
    assert(App.can_show_qr_code() == false)
    assert(App.show_qr_code({}, "https://github.com/o/home") == false)
    package.loaded["ui/widget/qrmessage"] = saved
    package.preload["ui/widget/qrmessage"] = saved_preload
    UIManager.show = old_show
end)() end

local app = {
    state = { beta_updates = false },
}

App.toggle_beta_updates(app)

assert(app.state.beta_updates)
assert(settings.beta_updates == true)

app.state.alpha_updates = false
app.state.alpha_updates_unlocked = false
app.state.update_version_taps = 0
App.toggle_alpha_updates(app)
assert(not app.state.alpha_updates)
for _i = 1, 9 do
    assert(not App.tap_update_version(app))
end
assert(App.tap_update_version(app))
assert(app.state.alpha_updates_unlocked)
assert(settings.alpha_updates_unlocked == true)
App.toggle_alpha_updates(app)
assert(app.state.alpha_updates)
assert(settings.alpha_updates == true)
app.state.packages = { { latest_version = "2.0.0-alpha1" } }
App.toggle_alpha_updates(app)
assert(not app.state.alpha_updates)
assert(settings.alpha_updates == false)
assert(#app.state.packages == 0 and app.settings_requires_reload)

local filtered_app = {
    state = {
        packages = {},
        filter_installable = false,
        beta_updates = false,
        show_kindle_scriptlets = false,
    },
    client = {
        list_packages = function()
            return true, {
                { id = "reader", repo = "ZenLabs" },
                { id = "scriptlet", repo = "KindleForge" },
                { id = "zenlabs-scriptlet", repo = "ZenLabs", platforms = { "kindle" } },
                { id = "zenlabs-koreader-kindle", repo = "ZenLabs", platforms = { "kindle", "koreader" } },
            }
        end,
    },
}
local packages_ok, visible_packages = App.load_packages(filtered_app)
assert(packages_ok and #visible_packages == 1 and visible_packages[1].id == "reader")
filtered_app.state.show_kindle_scriptlets = true
packages_ok, visible_packages = App.load_packages(filtered_app, false, true)
assert(packages_ok and #visible_packages == 4)

local platform_app = {
    state = { show_kindle_scriptlets = false },
    daemon = {
        detect_platform = function() return "kindle" end,
        package_platform_filter = function() return "kindle,koreader" end,
    },
}
assert(App.package_platforms(platform_app) == "koreader")
platform_app.state.show_kindle_scriptlets = true
assert(App.package_platforms(platform_app) == "kindle,koreader")

local kindle_repo_actions = {}
local kindle_settings_refreshes = 0
local kindle_app = {
    busy = false,
    state = {
        page = "settings",
        show_kindle_scriptlets = false,
        packages = { { id = "reader" } },
        repos = { { name = "ZenLabs" } },
        filters = { installed = "" },
        readme_cache = { reader = {} },
    },
    image_files = { reader = "cover.png" },
    daemon = {
        detect_platform = function() return "kindle" end,
        kindle_kpm_installed = function() return false end,
    },
    client = {
        list_repos = function() return true, { { name = "ZenLabs" } } end,
        add_repo = function(_i, name, url)
            table.insert(kindle_repo_actions, { action = "add", name = name, url = url })
            return true
        end,
        refresh_repos = function()
            table.insert(kindle_repo_actions, { action = "refresh" })
            return true
        end,
    },
    kindle_scriptlets_available = App.kindle_scriptlets_available,
    refresh = function() kindle_settings_refreshes = kindle_settings_refreshes + 1 end,
}
assert(App.kindle_scriptlets_available(kindle_app))
kindle_app.daemon.kindle_kpm_installed = function() return true end
assert(App.kindle_scriptlets_available(kindle_app))
App.toggle_kindle_scriptlets(kindle_app)
assert(kindle_app.state.show_kindle_scriptlets)
assert(settings.show_kindle_scriptlets == true)
assert(kindle_repo_actions[1].action == "add")
assert(kindle_repo_actions[1].name == "KindleForge")
assert(kindle_repo_actions[1].url == "https://kf.penguins184.xyz")
assert(kindle_repo_actions[2].action == "refresh")
assert(#kindle_app.state.packages == 0 and #kindle_app.state.repos == 0)
assert(next(kindle_app.state.readme_cache) == nil and next(kindle_app.image_files) == nil)
assert(kindle_app.settings_requires_reload and kindle_settings_refreshes == 1)

kindle_app.client.list_repos = function()
    return true, { { name = "KindleForge", url = "https://kf.penguins184.xyz" } }
end
kindle_app.client.remove_repo = function(_i, name)
    table.insert(kindle_repo_actions, { action = "remove", name = name })
    return true
end
App.toggle_kindle_scriptlets(kindle_app)
assert(not kindle_app.state.show_kindle_scriptlets)
assert(settings.show_kindle_scriptlets == false)
assert(kindle_repo_actions[3].action == "remove" and kindle_repo_actions[3].name == "KindleForge")
assert(kindle_repo_actions[4].action == "refresh")

-- KindleForge can fail to refresh while the other sources succeed: say so.
kindle_app.client.list_repos = function() return true, { { name = "ZenLabs" } } end
kindle_app.client.refresh_repos = function()
    return true, {
        ok = true, partial = true,
        failed = { { name = "KindleForge", error = "forbidden", status = 403 } },
    }
end
kindle_app.state.readme_cache = { reader = {} }
modal_message = nil
App.toggle_kindle_scriptlets(kindle_app)
assert(kindle_app.state.show_kindle_scriptlets and not kindle_app.busy)
assert(modal_message == "Could not refresh repositories: KindleForge (HTTP 403)")
assert(next(kindle_app.state.readme_cache) == nil)

kindle_app.client.refresh_repos = function() return false, "timeout" end
App.toggle_kindle_scriptlets(kindle_app)
assert(not kindle_app.state.show_kindle_scriptlets)
assert(modal_message == "Could not refresh repositories: timeout")

app.state.advanced = false
App.toggle_advanced(app)
assert(app.state.advanced)
assert(settings.advanced_queue == true)

local advanced_app = {
    state = {
        page = "settings",
        active_tab = "home",
        scroll = {},
        advanced = false,
        manual_version_picker = false,
        show_all_builds = false,
        beta_updates = false,
        direct_github = false,
        filter_installable = true,
        packages = { { id = "reader" } },
    },
    client = {},
    daemon = { state_home = function() return "/tmp/zenpm-missing-token-dir" end },
    reset_scroll = App.reset_scroll,
    clear_status = function() end,
    refresh = function() end,
    settings_origin = { page = "home", active_tab = "home" },
}
App.show_advanced_settings(advanced_app)
assert(advanced_app.state.page == "advanced_settings")
assert(advanced_app.state.scroll.advanced_settings == 0)
App.toggle_filter_installable(advanced_app)
assert(not advanced_app.state.filter_installable)
assert(#advanced_app.state.packages == 0)
assert(advanced_app.settings_requires_reload)
App.toggle_direct_github(advanced_app)
assert(advanced_app.state.direct_github)
assert(settings.direct_github == true)
App.show_updates_settings(advanced_app)
assert(advanced_app.state.page == "updates_settings")
assert(advanced_app.state.scroll.updates_settings == 0)
App.show_about(advanced_app)
assert(advanced_app.state.page == "about_settings")
assert(advanced_app.state.scroll.about_settings == 0)
App.show_settings(advanced_app)
assert(advanced_app.state.page == "settings")
assert(advanced_app.settings_origin.page == "home")

local direct_release_action
App.start_package_action({
    state = { direct_github = true },
    prompt_default_package_version = function(_i, _j, _k, action)
        direct_release_action = action
    end,
}, {
    id = "reader",
    source = "https://github.com/owner/reader",
    platforms = { "koreader" },
}, "install")
assert(direct_release_action == "install")

local cli_installs = 0
local cli_app = {
    daemon = {
        install_cli_wrapper = function()
            cli_installs = cli_installs + 1
            return true
        end,
    },
}
App.install_cli(cli_app)
assert(cli_installs == 1)
assert(modal_message == "ZenPM command-line interface installed.")

cli_app.daemon.install_cli_wrapper = function() return false end
App.install_cli(cli_app)
assert(modal_message == "Could not install the ZenPM command-line wrapper.")

local zenpm_package = { id = "zenpm-koreader" }
assert(App.package_icon_file({}, zenpm_package) == "assets/zenpm.svg")

local svg_file, svg_is_icon = App.package_icon_file({
    image_file_for = function() return "/tmp/package-icon.svg" end,
}, { icon_url = "https://example.test/package-icon.svg" })
assert(svg_file == "/tmp/package-icon.svg" and svg_is_icon)

local release_requests = 0
local zenpm_versions = App.load_package_releases({
    state = { beta_updates = false },
    client = {
        get_package_releases = function(_i, id)
            release_requests = release_requests + 1
            assert(id == "zenpm-koreader")
            return true, {
                releases = {
                    { tag_name = "v1.2.3" },
                },
            }
        end,
    },
}, zenpm_package)
assert(release_requests == 1)

local channel_releases = App.load_package_releases({
    state = { beta_updates = true, alpha_updates = false },
    client = {
        get_package_releases = function()
            return true, { releases = {
                { tag_name = "v2.0.0-alpha1" },
                { tag_name = "v2.0.0-beta1", prerelease = true },
                { tag_name = "v1.0.0" },
            } }
        end,
    },
}, { id = "zen-ui" })
assert(#channel_releases == 2 and channel_releases[1].tag_name == "v2.0.0-beta1")

do
local direct_release_requests = 0
local direct_pkg = {
    id = "reader", source = "https://github.com/owner/reader", platforms = { "koreader" },
}
local direct_release_app = {
    state = { beta_updates = false, direct_github = true },
    client = {
        get_package_releases = function(_i, _j, direct)
            assert(direct)
            direct_release_requests = direct_release_requests + 1
            return true, { releases = { { tag_name = "v1.3.0" }, { tag_name = "v1.4.0" } } }
        end,
    },
}
local direct_releases = App.load_package_releases(direct_release_app, direct_pkg)
assert(direct_releases[1].tag_name == "v1.4.0")
App.load_package_releases(direct_release_app, direct_pkg)
assert(direct_release_requests == 1)
end

local alpha_channel_releases = App.load_package_releases({
    state = { beta_updates = true, alpha_updates = true },
    client = {
        get_package_releases = function()
            return true, { releases = {
                { tag_name = "v2.0.0-alpha1", prerelease = true },
                { tag_name = "v2.0.0-beta1", prerelease = true },
                { tag_name = "v1.0.0" },
            } }
        end,
    },
}, { id = "zen-ui" })
assert(#alpha_channel_releases == 2 and alpha_channel_releases[1].tag_name == "v2.0.0-alpha1"
    and alpha_channel_releases[2].tag_name == "v1.0.0")

local non_zenos_alpha_releases = App.load_package_releases({
    state = { beta_updates = false, alpha_updates = true },
    client = {
        get_package_releases = function()
            return true, { releases = {
                { tag_name = "v2.0.0-alpha1", prerelease = true },
                { tag_name = "v1.0.0" },
            } }
        end,
    },
}, { id = "other-package" })
assert(#non_zenos_alpha_releases == 1 and non_zenos_alpha_releases[1].tag_name == "v1.0.0")

local source_fallback_action
App.prompt_latest_package_build({
    state = { beta_updates = false },
    load_package_releases = App.load_package_releases,
    client = {
        get_package_releases = function()
            return true, { releases = {} }
        end,
    },
    queue_package_action = function(_i, _j, action, asset)
        source_fallback_action = { action = action, asset = asset }
    end,
}, {
    id = "source-only",
    source_type = "source",
    versions_url = "https://repo.example/source-only/versions.json",
}, nil, "install")
assert(source_fallback_action.action == "install")
assert(source_fallback_action.asset == nil)

local failed_release_app = {
    state = {
        beta_updates = false,
        release_notes_cache = {},
    },
    client = {
        get_package_release_notes = function()
            return false, "ZenPM backend returned HTTP 502: README request returned HTTP 404", 502
        end,
    },
}
local failed_release = {
    id = "reader",
    release_notes_url = "https://repo.example/reader/RELEASE_NOTES.md",
}
App.load_package_release_notes(failed_release_app, failed_release)
assert(failed_release.release_notes == "")
assert(failed_release.release_notes_error_code == 404)
assert(failed_release.release_notes_error == "ZenPM backend returned HTTP 502: README request returned HTTP 404")
-- A failure is not kept: once the network is back, the next visit loads them.
assert(next(failed_release_app.state.release_notes_cache) == nil)
assert(logged_warnings[#logged_warnings]:find("could not load release notes", 1, true))

local failed_readme_app = {
    state = {
        page = "search",
        active_tab = "search",
        beta_updates = false,
        readme_cache = {},
    },
    ensure_backend = function() return true end,
    load_packages = function()
        return true, {
            { id = "reader", readme_url = "https://repo.example/reader/README.md" },
        }
    end,
    client = {
        get_package_readme = function()
            return false, "connection timed out"
        end,
    },
    reset_scroll = function() end,
    clear_status = function() end,
    refresh = function() end,
}
App.show_package_details(failed_readme_app, "reader")
assert(failed_readme_app.state.current_package.readme_error_code == nil)
assert(failed_readme_app.state.current_package.readme_error == "connection timed out")
assert(failed_readme_app.state.readme_cache.reader == nil)
assert(logged_warnings[#logged_warnings]:find("could not load README", 1, true))
assert(zenpm_versions[1].tag_name == "v1.2.3")

do
for _i, case in ipairs({
    { category = "plugins", tab = "readme" },
    { category = "koreaderpatches", tab = "patches" },
    { category = "iconpacks", tab = "iconpacks" },
}) do
    local pkg = {
        id = "zenfm", category = case.category,
        readme_url = "https://repo.example/zenfm/README.md",
        assets = { { asset = "package.zip" } },
    }
    local details_app = {
        state = { page = "search", active_tab = "search", readme_cache = {} },
        ensure_backend = function() return true end,
        load_packages = function() return true, { pkg } end,
        client = {
            get_package_readme = function(_j, id)
                assert(id == "zenfm")
                return true, { readme = "Package README" }, 200
            end,
        },
        reset_scroll = function(self, key)
            if key then assert(key == "package:zenfm:" .. self.state.details_tab) end
        end,
        clear_status = function() end,
        refresh = function() end,
    }
    App.show_package_details(details_app, "zenfm")
    assert(details_app.state.details_tab == "readme")
    assert(details_app.state.current_package.readme == "Package README")
    App.show_package_details(details_app, "zenfm", "search", false, case.tab)
    assert(details_app.state.details_tab == case.tab)
    App.set_package_details_tab(details_app)
    assert(details_app.state.details_tab == "readme")
    App.set_package_details_tab(details_app, case.tab)
    assert(details_app.state.details_tab == case.tab)
    pkg.assets = {}
    App.show_package_details(details_app, "zenfm", "search", false, case.tab)
    assert(details_app.state.details_tab == "readme")
    App.set_package_details_tab(details_app, case.tab)
    assert(details_app.state.details_tab == "readme")
end
end

do
local catalog_pkg = {
    id = "reader", source = "https://github.com/owner/reader", version = "v1.0.0",
    platforms = { "koreader" }, installed = true, installed_version = "v1.0.0", update_available = false,
}
local live_release_requests = 0
local live_details_app = {
    state = { page = "installed", active_tab = "installed", direct_github = true, readme_cache = {} },
    ensure_backend = function() return true end,
    load_packages = function() return true, { catalog_pkg } end,
    client = {
        get_package_releases = function(_i, id, direct)
            assert(id == "reader" and direct)
            live_release_requests = live_release_requests + 1
            return true, { releases = {
                { tag_name = "v2.0.0-beta", prerelease = true },
                { tag_name = "v1.3.0" },
                { tag_name = "v1.4.0" },
            } }
        end,
    },
    reset_scroll = function() end,
    clear_status = function() end,
    refresh = function() end,
}
App.show_package_details(live_details_app, "reader")
assert(live_details_app.state.current_package.github_latest_version == "v1.4.0")
assert(live_details_app.state.current_package.update_available)
assert(live_details_app.state.current_package.latest_release == "v1.4.0")
assert(catalog_pkg.version == "v1.4.0" and catalog_pkg.update_available)
live_details_app.state.beta_updates = true
live_details_app.state.alpha_updates = true
App.show_package_details(live_details_app, "reader")
assert(live_details_app.state.current_package.latest_version == "v2.0.0-beta")
local cached_releases = App.load_package_releases(live_details_app, catalog_pkg)
assert(cached_releases[1].tag_name == "v2.0.0-beta")
assert(live_release_requests == 1)
end

local about_app = {
    daemon = {
        plugin_version = function() error("About must not use the plugin version") end,
        installed_backend_version = function() return "1.2.3" end,
    },
}
assert(App.current_version(about_app) == "1.2.3")

modal_message = nil
local failed_refresh_app = {
    state = {
        readme_cache = { reader = { readme = "Cached README" } },
    },
    client = {
        refresh_repos = function(_i, async)
            assert(async == true)
            return true
        end,
        repo_refresh_status = function()
            return true, { refreshing = false, ok = false, error = "upstream returned HTTP 403" }
        end,
    },
}
App.refresh_repos(failed_refresh_app)
assert(modal_message == "Refresh failed\nupstream returned HTTP 403")
assert(failed_refresh_app.state.readme_cache.reader.readme == "Cached README")

-- When every source fails, the backend names them: show that, not its HTTP 500.
failed_refresh_app.client.repo_refresh_status = function()
    return true, {
        refreshing = false,
        ok = false,
        failed = { { name = "ZenLabs", error = "dial tcp: no route to host" }, { name = "ReaderBackdrop", status = 403 } },
    }
end
App.refresh_repos(failed_refresh_app)
assert(modal_message == "Refresh failed\nCould not refresh repositories: ZenLabs, ReaderBackdrop (HTTP 403)")
assert(failed_refresh_app.state.readme_cache.reader.readme == "Cached README")

local refreshed_app = {
    state = {
        readme_cache = { reader = { readme = "Cached README" } },
    },
    client = {
        refresh_repos = function() return true end,
        repo_refresh_status = function() return true, { refreshing = false, ok = true } end,
    },
    load_packages = function() return true, {} end,
    load_repos = function() end,
    reload_current_page = function() end,
}
App.refresh_repos(refreshed_app)
assert(next(refreshed_app.state.readme_cache) == nil)
assert(modal_message == "Updated: 0 packages")

-- One unavailable source must not stop the others from being reloaded.
refreshed_app.state.readme_cache.reader = { readme = "Cached README" }
local manual_polls = 0
refreshed_app.client.repo_refresh_status = function()
    manual_polls = manual_polls + 1
    if manual_polls == 1 then return false, "timeout" end
    if manual_polls == 2 then return true, { refreshing = true } end
    return true, {
        refreshing = false, ok = true, partial = true,
        failed = { { name = "ReaderBackdrop", error = "forbidden", status = 403 }, { name = "Offline", error = "timeout" } },
    }
end
refreshed_app.load_packages = function() return true, { {}, {} } end
local refresh_callback_called = false
App.refresh_repos(refreshed_app, function() refresh_callback_called = true end)
assert(manual_polls == 3 and refresh_callback_called)
assert(next(refreshed_app.state.readme_cache) == nil)
assert(modal_message == "Updated: 2 packages\nCould not refresh repositories: ReaderBackdrop (HTTP 403), Offline")

-- Without a network every source fails for one reason: say it once, after the names.
do
local offline_reason = "No network connection. Turn on Wi-Fi, then try again."
refreshed_app.client.repo_refresh_status = function()
    return true, {
        refreshing = false, ok = true, partial = true,
        failed = {
            { name = "ZenLabs", error = "lookup repo.zen-labs.org", message = offline_reason },
            { name = "KindleForge", error = "lookup kindleforge", message = offline_reason },
            { name = "ReaderBackdrop", status = 503, message = "The server at example.org is having problems (HTTP 503). Try again later." },
        },
    }
end
App.refresh_repos(refreshed_app)
assert(modal_message == "Updated: 2 packages\nCould not refresh repositories: ZenLabs, KindleForge, ReaderBackdrop\n"
    .. offline_reason .. "\nThe server at example.org is having problems (HTTP 503). Try again later.")
end

local open_refreshes = 0
local open_catalog_reloads = 0
local open_status_polls = 0
local open_catalog_loads = 0
local opened_app = {
    backend_ready = true,
    view = {},
    state = {
        readme_cache = { reader = { readme = "Cached README" } },
    },
    client = {
        refresh_repos = function(_i, async)
            assert(async == true)
            open_refreshes = open_refreshes + 1
            return true
        end,
        repo_refresh_status = function()
            open_status_polls = open_status_polls + 1
            if open_status_polls == 1 then return false, "timeout" end
            return true, { refreshing = open_status_polls == 2, ok = false }
        end,
    },
    load_packages = function(_i, check_updates, force, timeout)
        assert(not check_updates and force and timeout.total == 1)
        open_catalog_loads = open_catalog_loads + 1
        return open_catalog_loads > 1
    end,
    load_repos = function() end,
    reload_current_page = function() open_catalog_reloads = open_catalog_reloads + 1 end,
    refresh_catalog_on_open = App.refresh_catalog_on_open,
}
App.refresh_catalog_on_open(opened_app)
assert(open_refreshes == 1)
assert(open_status_polls == 4)
assert(next(opened_app.state.readme_cache) == nil)
assert(open_catalog_reloads == 1)

network_connected = false
opened_app.state.readme_cache.reader = { readme = "Cached README" }
App.refresh_catalog_on_open(opened_app)
assert(open_refreshes == 1)
assert(not opened_app.catalog_refreshing)
assert(type(network_retry_callback) == "function")
assert(opened_app.state.readme_cache.reader.readme == "Cached README")

network_connected = true
local retry_catalog_refresh = network_retry_callback
network_retry_callback = nil
retry_catalog_refresh()
assert(open_refreshes == 2)
assert(next(opened_app.state.readme_cache) == nil)
assert(open_catalog_reloads == 2)

local interrupted_catalog_callback
local interrupted_catalog_loads = 0
local interrupted_catalog_reloads = 0
local interrupted_catalog_app = {
    backend_ready = true,
    view = {},
    state = {
        readme_cache = { reader = { readme = "Cached README" } },
    },
    client = {
        refresh_repos = function() return true end,
        repo_refresh_status = function() error("must not poll a stopped backend") end,
    },
    load_packages = function() interrupted_catalog_loads = interrupted_catalog_loads + 1 end,
    load_repos = function() end,
    reload_current_page = function() interrupted_catalog_reloads = interrupted_catalog_reloads + 1 end,
}
local refresh_ui = require("ui/uimanager")
local original_refresh_schedule = refresh_ui.scheduleIn
refresh_ui.scheduleIn = function(_i, _j, callback) interrupted_catalog_callback = callback end
App.refresh_catalog_on_open(interrupted_catalog_app)
assert(interrupted_catalog_app.catalog_refreshing)
App.refresh_catalog_on_open(interrupted_catalog_app)
interrupted_catalog_app.backend_ready = false
interrupted_catalog_callback()
refresh_ui.scheduleIn = original_refresh_schedule
assert(not interrupted_catalog_app.catalog_refreshing)
assert(interrupted_catalog_loads == 0)
assert(interrupted_catalog_reloads == 0)
assert(interrupted_catalog_app.state.readme_cache.reader.readme == "Cached README")
interrupted_catalog_app.view = {}
interrupted_catalog_app.backend_ready = true
interrupted_catalog_app.catalog_refreshing = true
interrupted_catalog_callback()
assert(interrupted_catalog_app.catalog_refreshing, "an old callback must not alter a reopened view")

local reload_tab
local reload_full_refresh
App.reload_current_page({
    state = { page = "home", active_tab = "home" },
    navigate = function(_i, tab, full_refresh)
        reload_tab = tab
        reload_full_refresh = full_refresh
    end,
})
assert(reload_tab == "home")
assert(reload_full_refresh == false)

local back_routes = {
    category_details = "show_categories",
    source_details = "show_sources",
    package_details = "go_back_from_details",
    queue = "close_queue",
    advanced_settings = "show_settings",
    updates_settings = "show_settings",
    about_settings = "show_settings",
    settings = "close_settings",
}
for page, method in pairs(back_routes) do
    local calls = 0
    local back_app = { state = { page = page } }
    back_app[method] = function() calls = calls + 1 end
    App.go_back(back_app)
    assert(calls == 1)
end

local quit_calls = 0
App.go_back({
    state = { page = "home" },
    quit = function() quit_calls = quit_calls + 1 end,
})
assert(quit_calls == 1)

local navigation_refreshes = {}
local navigation_app = {
    view = {
        refresh = function(_i, full_refresh)
            table.insert(navigation_refreshes, full_refresh)
        end,
    },
    show_featured = function(self) App.refresh(self) end,
}
App.navigate(navigation_app, "home")
App.navigate(navigation_app, "home", false)
assert(navigation_refreshes[1] == true)
assert(navigation_refreshes[2] == false)

do
    local tabs = dofile(root .. "/zenpm_constants.lua").TABS
    assert(#tabs == 4)
    for _i, tab in ipairs(tabs) do assert(tab.id ~= "changes") end

    local list_app = App:new({})
    assert(list_app.state.sorts.search == "published_at_desc")
    assert(list_app.state.sorts.installed == "name_asc")
    assert(list_app.state.sorts.installed_images == "installed_at_desc")
    settings.sorts = { search = "stars", installed = "update_available" }
    settings.discover_sort_migrated = nil
    local saved_app = App:new({})
    assert(saved_app.state.sorts.search == "published_at_desc")
    assert(settings.sorts.search == "published_at_desc")
    assert(settings.discover_sort_migrated == true)
    assert(saved_app.state.sorts.installed == "name_asc")
    assert(saved_app.state.sorts.installed_images == "installed_at_desc")
    settings.sorts = nil

    local packages = {
        { id = "alpha", name = "Alpha", description = "Zulu", published_at = os.date("!%Y-%m-%dT%H:%M:%SZ"), stars = 100 },
        { id = "zulu", name = "Zulu", installed = true, update_available = true, stars = 2 },
        { id = "beta", name = "Beta", installed = true, category = "fonts", published_at = os.date("!%Y-%m-%dT%H:%M:%SZ"), stars = 1 },
        { id = "gamma", name = "Gamma", published_at = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 24 * 60 * 60), stars = 200 },
        { id = "wallpaper", name = "Wallpaper", category = "wallpapers", installed = true },
        { id = "screensaver", name = "Screensaver", category = "screensavers", installed = true, installed_at = "2026-08-01T10:00:00Z" },
        { id = "screensaver-z", name = "ZZ Screensaver", category = "screensavers", installed = true, installed_at = "2026-08-02T10:00:00Z" },
    }
    local refreshes = 0
    list_app.ensure_backend = function() return true end
    list_app.set_loading = function() end
    list_app.load_packages = function() return true, packages end
    list_app.clear_status = function() end
    list_app.refresh = function() refreshes = refreshes + 1 end
    list_app:navigate("search")
    assert(list_app.state.page == "search" and list_app.state.active_tab == "search")
    assert(#list_app.state.packages == 7 and #list_app.state.discover_packages == 4)
    assert(#list_app.state.visible_packages == 4 and refreshes == 1)
    assert(list_app.state.visible_packages[1].id == "beta")
    assert(list_app.state.visible_packages[2].id == "alpha")
    assert(list_app.state.visible_packages[3].id == "gamma")
    assert(list_app.state.visible_packages[4].id == "zulu")
    list_app:prompt_sort("search")
    assert(modal_rows[1].text == "Recently updated" and modal_rows[1].checked_func())
    modal_rows[2].callback()
    assert(list_app.state.sorts.search == "stars")
    assert(list_app.state.visible_packages[1].id == "beta")
    assert(list_app.state.visible_packages[2].id == "gamma")
    assert(App:new({}).state.sorts.search == "stars")
    list_app:set_filter("search", "zulu")
    assert(#list_app.state.visible_packages == 1 and list_app.state.visible_packages[1].id == "zulu")

    list_app:navigate("installed")
    assert(list_app.state.page == "installed" and list_app.state.active_tab == "installed")
    assert(#list_app.state.visible_packages == 2 and list_app.state.visible_packages[1].id == "zulu")
    assert(#list_app.state.installed_packages == 5)
    list_app:show_installed("screensavers")
    assert(list_app:scroll_key() == "installed:screensavers")
    assert(#list_app.state.visible_packages == 2 and list_app.state.visible_packages[1].id == "screensaver-z")
    list_app:reload_current_page()
    assert(list_app.state.installed_folder == "screensavers")
    list_app:prompt_sort("installed_images")
    assert(#modal_rows == 4 and modal_rows[3].checked_func())
    modal_rows[1].callback()
    assert(list_app.state.visible_packages[1].id == "screensaver")
    list_app:prompt_sort("installed_images")
    modal_rows[2].callback()
    assert(list_app.state.installed_folder == "screensavers" and list_app.state.visible_packages[1].id == "screensaver-z")
    assert(list_app.state.sorts.installed == "name_asc" and list_app.state.sorts.installed_images == "name_desc")
    assert(App:new({}).state.sorts.installed_images == "name_desc")
    list_app:refresh_queue_package_state()
    assert(list_app.state.visible_packages[1].id == "screensaver-z")
    list_app:show_package_details("screensaver", "installed")
    list_app:go_back_from_details()
    assert(list_app.state.installed_folder == "screensavers" and list_app.state.page == "installed")
    list_app:go_back()
    assert(list_app.state.installed_folder == nil and #list_app.state.visible_packages == 2)
    list_app:set_sort("installed", "name_desc")
    assert(list_app.state.sorts.installed_images == "name_desc")
    list_app:set_sort("installed", "name_asc")
    list_app:show_installed("wallpapers")
    assert(#list_app.state.visible_packages == 1 and list_app.state.visible_packages[1].id == "wallpaper")
    list_app:prompt_sort("installed_images")
    assert(modal_rows[2].checked_func())
    list_app:navigate("installed")
    assert(list_app.state.installed_folder == nil and #list_app.state.visible_packages == 2)
    list_app:prompt_sort("installed")
    assert(#modal_rows == 4 and modal_rows[1].text == "Name (A-Z)" and modal_rows[1].checked_func())
    for _i, category in ipairs({ "screensavers", "wallpapers" }) do
        list_app.state.current_category = { id = category }
        list_app:prompt_sort("category")
        assert(modal_rows[1].text == "Downloads" and modal_rows[1].icon == "download")
        assert(#modal_rows == 4 and modal_rows[3].text == "Date added (newest first)"
            and modal_rows[4].text == "Date added (oldest first)")
    end
    list_app.state.current_repo = { name = "ReaderBackdrop" }
    list_app:prompt_sort("source")
    assert(modal_rows[1].text == "Downloads" and modal_rows[1].icon == "download")
    list_app:set_installed_category_filter("fonts")
    assert(#list_app.state.visible_packages == 1 and list_app.state.visible_packages[1].id == "beta")
    list_app:set_installed_category_filter("")
    local before_queue_page = list_app.state.visible_packages
    list_app.state.page = "category"
    list_app:refresh_queue_package_state()
    assert(list_app.state.visible_packages == before_queue_page)
    list_app.state.page = "queue"
    list_app:refresh_queue_package_state()
    assert(list_app.state.visible_packages[1].id == "zulu")
    packages[2].update_available = false
    list_app:refresh_queue_package_state()
    assert(list_app.state.visible_packages[1].id == "beta")
    list_app.state.readerbackdrop.enabled = true
    list_app:navigate("categories")
    assert(list_app.state.categories[3].count_label == "2085")
    assert(list_app.state.categories[4].id == "wallpapers"
        and list_app.state.categories[4].count == 1
        and list_app.state.categories[4].count_label == "10")
    settings.sorts = nil
end

local shown_catalog_refreshes = 0
local show_sequence = {}
App.show({
    view = {},
    backend_ready = true,
    state = { active_tab = "home" },
    intercept_koreader_exit = function() end,
    finish_deferred_font_uninstalls = function() end,
    navigate = function() table.insert(show_sequence, "navigate") end,
    schedule_plugin_scan_after_open = function() end,
    refresh_catalog_on_open = function()
        shown_catalog_refreshes = shown_catalog_refreshes + 1
        table.insert(show_sequence, "refresh")
    end,
})
assert(shown_catalog_refreshes == 1)
assert(show_sequence[1] == "refresh")
assert(show_sequence[2] == "navigate")

local started_catalog_refreshes = 0
local backend_start_sequence = {}
App.backend_started({
    state = {},
    finish_deferred_font_uninstalls = function() end,
    clear_status = function() end,
    refresh = function() end,
    schedule_plugin_scan_after_open = function() end,
    refresh_catalog_on_open = function()
        started_catalog_refreshes = started_catalog_refreshes + 1
        table.insert(backend_start_sequence, "refresh")
    end,
}, {}, function() table.insert(backend_start_sequence, "ready") end)
assert(started_catalog_refreshes == 1)
assert(backend_start_sequence[1] == "refresh")
assert(backend_start_sequence[2] == "ready")

local UIManager = require("ui/uimanager")
local original_schedule_in = UIManager.scheduleIn
local backend_health_callback
UIManager.scheduleIn = function(_i, delay, callback)
    assert(delay == 60)
    backend_health_callback = callback
end
local backend_health_checks = 0
local backend_health_restarts = 0
local backend_health_loading
local backend_health_app = {
    view = {},
    state = {},
    daemon = {
        is_android = function() return true end,
        health_matches = function(_i, data) return data and data.version == "1.2.3" end,
    },
    client = {
        health = function()
            backend_health_checks = backend_health_checks + 1
            if backend_health_checks == 1 then return true, { version = "1.2.3" } end
            return false
        end,
    },
    finish_deferred_font_uninstalls = function() end,
    clear_status = function() end,
    refresh = function() end,
    schedule_plugin_scan_after_open = function() end,
    refresh_catalog_on_open = function() end,
    set_loading = function(_i, message) backend_health_loading = message end,
    start_backend_then_reload = function() backend_health_restarts = backend_health_restarts + 1 end,
}
App.backend_started(backend_health_app, { version = "1.2.3" })
assert(type(backend_health_callback) == "function")
local first_backend_health_callback = backend_health_callback
backend_health_callback = nil
first_backend_health_callback()
assert(backend_health_checks == 1)
assert(backend_health_app.backend_ready)
assert(type(backend_health_callback) == "function")
local second_backend_health_callback = backend_health_callback
backend_health_callback = nil
second_backend_health_callback()
assert(backend_health_checks == 2)
assert(not backend_health_app.backend_ready)
assert(backend_health_restarts == 1)
assert(backend_health_loading == "Loading packages, please wait")
backend_health_app.backend_ready = true
backend_health_app.view = {}
backend_health_app.restore_koreader_exit = function() end
backend_health_app.daemon.stop_standalone_backend = function() end
App.schedule_android_backend_health_check(backend_health_app)
local stale_backend_health_callback = backend_health_callback
backend_health_app.view = nil
App.close(backend_health_app)
stale_backend_health_callback()
assert(backend_health_checks == 2)
assert(backend_health_restarts == 1)
UIManager.scheduleIn = original_schedule_in

do
    local scan_calls, reloads = 0, 0
    local scan_app = {
        view = {},
        scan_plugins_on_open = true,
        state = { packages = {{ id = "reader" }} },
        client = {
            scan_installed_plugins = function()
                scan_calls = scan_calls + 1
                if scan_calls == 1 then return false, "operation lock busy: operation" end
                return true
            end,
        },
        scan_plugins_after_open = App.scan_plugins_after_open,
        reload_current_page = function() reloads = reloads + 1 end,
    }
    App.scan_plugins_after_open(scan_app, 1)
    assert(scan_calls == 2 and reloads == 1 and not scan_app.scan_plugins_on_open)
end

local sources_menu_calls = 0
App.show_actions({
    show_sources = function() sources_menu_calls = sources_menu_calls + 1 end,
})
assert(modal_title == "ZenPM")
assert(#modal_rows == 5)
assert(modal_rows[2].text == "Sources")
assert(modal_rows[3].text == "Report a Bug")
for _i, row in ipairs(modal_rows) do
    assert(row.text ~= "About" and row.text ~= "Update")
end
modal_rows[2].callback()
assert(sources_menu_calls == 1)

local update_result
local trapper_required = false
package.preload["ui/trapper"] = function()
    trapper_required = true
    return {}
end
local trap_widget = { dismiss_callback = function() end }
App.run_update_task({
    daemon = {
        is_android = function() return false end,
        detect_platform = function() return "kobo" end,
    },
}, function()
    return true, true, "1.2.3"
end, trap_widget, function(...)
    update_result = { ... }
end)
assert(update_result[1] == true)
assert(update_result[2] == true)
assert(update_result[3] == true)
assert(update_result[4] == "1.2.3")
assert(trap_widget.dismiss_callback == nil)
assert(not trapper_required)

package.preload["ui/trapper"] = function()
    trapper_required = true
    return {
        wrap = function(_i, callback) callback() end,
    }
end
package.loaded["ui/trapper"] = nil
update_result = nil
App.run_update_task({
    daemon = {
        is_android = function() return false end,
        detect_platform = function() return "kindle" end,
    },
}, function()
    return true, true, "1.2.4"
end, nil, function(...)
    update_result = { ... }
end)
assert(update_result[1] == true)
assert(update_result[2] == true)
assert(update_result[3] == true)
assert(update_result[4] == "1.2.4")
assert(trapper_required)

local forced_subprocess_runs = 0
package.preload["ui/trapper"] = function()
    return {
        wrap = function(_i, callback) callback() end,
        dismissableRunInSubprocess = function(_i, task)
            forced_subprocess_runs = forced_subprocess_runs + 1
            return true, task()
        end,
    }
end
package.loaded["ui/trapper"] = nil
update_result = nil
App.run_update_task({
    daemon = {
        is_android = function() return false end,
        detect_platform = function() return "kindle" end,
    },
}, function()
    return true, true, "1.3.0"
end, trap_widget, function(...)
    update_result = { ... }
end, true)
assert(update_result[1] == true)
assert(update_result[2] == true)
assert(update_result[3] == true)
assert(update_result[4] == "1.3.0")
assert(trap_widget.dismiss_callback == nil)
assert(forced_subprocess_runs == 0)

do
    local old_schedule, old_unschedule = UIManager.scheduleIn, UIManager.unschedule
    local old_trapper = package.loaded["ui/trapper"]
    local deadline, removed, dismissed
    UIManager.scheduleIn = function(_i, delay, callback)
        assert(delay == 30)
        deadline = callback
    end
    UIManager.unschedule = function(_i, callback) removed = callback end
    for _i, outcome in ipairs({ "timeout", "success", "cancel" }) do
        deadline, removed, dismissed = nil, nil, false
        package.loaded["ui/trapper"] = {
            wrap = function(_j, callback) callback() end,
            dismissableRunInSubprocess = function(_j, task, widget)
                widget.dismiss_callback = function() dismissed = true end
                if outcome == "timeout" then
                    assert(deadline, "update checks need a deadline even when DNS hangs")
                    deadline()
                    return false
                end
                if outcome == "cancel" then return false end
                return true, task()
            end,
        }
        App.run_update_task({
            daemon = {
                is_android = function() return false end,
                detect_platform = function() return "kindle" end,
            },
        }, function() return true, true, "1.3.0" end, trap_widget, function(...)
            update_result = { ... }
        end, false, 30)
        assert(deadline and removed == deadline)
        assert(trap_widget.dismiss_callback == nil)
        if outcome == "timeout" then
            assert(dismissed and update_result[1] and update_result[2] and not update_result[3])
            assert(update_result[4]:find("timed out", 1, true))
        elseif outcome == "success" then
            assert(not dismissed and update_result[1] and update_result[4] == "1.3.0")
        else
            assert(not dismissed and update_result[1] == false)
        end
    end
    UIManager.scheduleIn, UIManager.unschedule = old_schedule, old_unschedule
    package.loaded["ui/trapper"] = old_trapper
end

local homepage_forced_in_process = false
modal_message = nil
App.apply_kindle_homepage_install({
    busy = false,
    state = { beta_updates = false },
    daemon = {},
    run_update_task = function(_i, task, _j, callback, force_in_process)
        homepage_forced_in_process = force_in_process
        local called, ok, result = task()
        callback(true, called, ok, result)
    end,
})
assert(homepage_forced_in_process)
assert(modal_message == "ZenPM v1.3.0 was copied to the Kindle homepage.")

local self_update_queued = 0
local self_action_app = {
    queue_self_update = function() self_update_queued = self_update_queued + 1 end,
}
App.start_package_action(self_action_app, { id = "zenpm-koreader", plugin_module = "zenpm" }, "update")
assert(self_update_queued == 1)

local scriptlet_action
local scriptlet_asset_requests = 0
local scriptlet_app = {
    client = {
        get_package_assets = function()
            scriptlet_asset_requests = scriptlet_asset_requests + 1
            return true, {}
        end,
    },
    queue_package_action = function(_i, _j, action, asset, opts)
        scriptlet_action = { action = action, asset = asset, opts = opts }
    end,
}
local scriptlet = {
    id = "kindle-browser",
    platforms = { "kindle" },
    versions_url = "https://repo.example/packages/kindle/browser/versions.json",
}
for _i, action in ipairs({ "install", "reinstall", "uninstall" }) do
    App.start_package_action(scriptlet_app, scriptlet, action)
    assert(scriptlet_asset_requests == 0)
    assert(scriptlet_action.action == action)
    assert(scriptlet_action.asset == nil)
end

local selected_update_build
modal_rows = nil
App.start_package_action({
    state = { direct_github = false },
    client = {
        get_package_assets = function()
            return true, {
                needs_choice = true,
                candidates = { { asset = "reader-kindle.zip" } },
            }
        end,
    },
    choose_package_asset = App.choose_package_asset,
    queue_package_action = function(_i, _j, action, asset, opts)
        selected_update_build = { action = action, asset = asset, release = opts.release }
    end,
}, { id = "reader" }, "update", nil, { release = "v1.2.3" })
assert(selected_update_build == nil)
assert(modal_title == "Choose a build for reader")
assert(#modal_rows == 1)
modal_rows[1].callback()
assert(selected_update_build.action == "update")
assert(selected_update_build.asset == "reader-kindle.zip")
assert(selected_update_build.release == "v1.2.3")

local scriptlet_entry = App.queue_entry_for({}, scriptlet, "update", nil, { release = "1.0.1" })
assert(scriptlet_entry.release == nil)

App.queue_package_action({
    state = { queue_running = false },
    queue_self_update = function() self_update_queued = self_update_queued + 1 return true end,
}, { id = "zenpm-koreader", plugin_module = "zenpm" }, "update")
assert(self_update_queued == 2)

local conflict_target = { id = "zen-ui", conflicts = { "simpleui" } }
local conflict_app = {
    state = {
        packages = {
            conflict_target,
            { id = "simpleui", name = "SimpleUI", installed = true, platforms = { "koreader" } },
        },
        queue = {},
    },
    package_disabled = function() return true end,
}
assert(#App.conflicting_packages(conflict_app, conflict_target) == 0)
conflict_app.package_disabled = function() return false end
assert(#App.conflicting_packages(conflict_app, conflict_target) == 1)

local simple_queue_opened = 0
modal_message = nil
local simple_queue_app = {
    state = { queue_running = false, queue = {}, packages = {} },
    conflicting_packages = function() return {} end,
    zen_ui_installed = function() return false end,
    queue_entry_for = App.queue_entry_for,
    show_queue = function() simple_queue_opened = simple_queue_opened + 1 end,
    refresh = function() error("simple actions should open the queue") end,
}
assert(App.queue_package_action(simple_queue_app, {
    id = "reader",
    installed = true,
}, "update", nil, {}))
assert(#simple_queue_app.state.queue == 1)
assert(simple_queue_opened == 1)
assert(modal_message == nil)

local expected_queue_opens = simple_queue_opened
for _i, action in ipairs({ "install", "reinstall", "downgrade", "uninstall" }) do
    simple_queue_app.state.queue = {}
    assert(App.queue_package_action(simple_queue_app, {
        id = "book-browser",
    }, action, nil, {}))
    expected_queue_opens = expected_queue_opens + 1
    assert(#simple_queue_app.state.queue == 1)
    assert(simple_queue_app.state.queue[1].action == action)
    assert(simple_queue_opened == expected_queue_opens)
    assert(modal_message == nil)
end

simple_queue_app.state.queue = {}
simple_queue_app.queue_self_update = App.queue_self_update
assert(App.queue_self_reinstall(simple_queue_app, {
    id = "zenpm-koreader",
}, "1.2.3", {}))
assert(#simple_queue_app.state.queue == 1)
assert(simple_queue_app.state.queue[1].action == "reinstall")
assert(simple_queue_opened == expected_queue_opens + 1)
assert(modal_message == nil)

local advanced_queue_refreshed = 0
simple_queue_app.state.advanced = true
simple_queue_app.state.queue = {}
simple_queue_app.show_queue = function() error("advanced updates should keep the existing flow") end
simple_queue_app.refresh = function() advanced_queue_refreshed = advanced_queue_refreshed + 1 end
assert(App.queue_package_action(simple_queue_app, {
    id = "reader",
    installed = true,
}, "update", nil, {}))
assert(advanced_queue_refreshed == 1)
assert(modal_message == "Added to Queue")

simple_queue_app.state.queue = {}
for _i, action in ipairs({ "uninstall", "install", "uninstall", "reinstall", "uninstall" }) do
    assert(App.queue_package_action(simple_queue_app, scriptlet, action))
    assert(#simple_queue_app.state.queue == 1)
    assert(simple_queue_app.state.queue[1].action == action)
    if action == "uninstall" then
        assert(modal_message == "Added to Queue")
    else
        assert(modal_message:find('This will install as a "book" on the Kindle homescreen.', 1, true))
    end
end

local companion_update_requests = 0
local companion_update_prerelease
local reinstalled_scan_calls = 0
local reinstalled_backend_restarts = 0
local reinstalled_result
App.apply_update({
    state = { beta_updates = true },
    daemon = {
        plugin_version = function() return "1.0" end,
        is_android = function() return true end,
        request_android_update = function(_i, allow_prerelease)
            companion_update_requests = companion_update_requests + 1
            companion_update_prerelease = allow_prerelease
            return true
        end,
        stop_standalone_backend = function() end,
    },
    client = {
        download_zenpm_update = function() return false, "missing", 404 end,
        scan_installed_plugins = function()
            reinstalled_scan_calls = reinstalled_scan_calls + 1
            return true
        end,
    },
    start_backend_then_reload = function()
        reinstalled_backend_restarts = reinstalled_backend_restarts + 1
    end,
    run_update_task = function(_i, task, _j, callback)
        local called, ok, result = task()
        callback(true, called, ok, result)
    end,
}, "v1.2.3", function(...)
    reinstalled_result = { ... }
end)
assert(companion_update_requests == 1)
assert(companion_update_prerelease == true)
assert(updater_reinstall_requests == 1)
assert(reinstalled_scan_calls == 1)
assert(reinstalled_backend_restarts == 1)
assert(reinstalled_result[1] == true and reinstalled_result[2] == "1.2.3")

local updated_scan_calls = 0
local updated_backend_restarts = 0
local updated_result
App.apply_update({
    state = { beta_updates = false },
    daemon = {
        plugin_version = function() return "1.0" end,
        is_android = function() return false end,
        stop_standalone_backend = function() end,
    },
    client = {
        download_zenpm_update = function() return false, "missing", 404 end,
        scan_installed_plugins = function()
            updated_scan_calls = updated_scan_calls + 1
            return true
        end,
    },
    start_backend_then_reload = function()
        updated_backend_restarts = updated_backend_restarts + 1
    end,
    run_update_task = function(_i, task, _j, callback)
        local called, ok, result = task()
        callback(true, called, ok, result)
    end,
}, function(...)
    updated_result = { ... }
end)
assert(updated_scan_calls == 1)
assert(updated_backend_restarts == 1)
assert(updated_result[1] == true and updated_result[2] == "1.2.4-beta3")

local persisted_update_failure
local failed_update_result
App.apply_update({
    state = { beta_updates = false },
    daemon = {
        plugin_version = function() return "1.0" end,
        is_android = function() return false end,
    },
    client = {
        download_zenpm_update = function() return false, "missing", 404 end,
        post_log = function(_i, message)
            persisted_update_failure = message
            return true
        end,
    },
    run_update_task = function(_i, _j, _k, callback)
        callback(true, true, false, "attempt to call a nil value")
    end,
}, function(...)
    failed_update_result = { ... }
end)
assert(failed_update_result[1] == false)
assert(failed_update_result[2] == "Update failed: attempt to call a nil value")
assert(persisted_update_failure == "ZenPM update failed: attempt to call a nil value")
assert(logged_warnings[#logged_warnings] == persisted_update_failure)

do
    status_message = nil
    local socket = require("socket")
    local saved_time, now = socket.gettime, 0
    socket.gettime = function() return now end
    local check_app = setmetatable({
        state = {},
        daemon = { plugin_version = function() return "1.7.5" end },
        client = { check_zenpm_update = function() return false, "missing", 404 end },
        run_update_task = function(self, _task, trap, callback, _force, timeout)
            assert(self:package_progress_view().detail == "Checking for update...")
            assert(next(trap) == nil and timeout == 30)
            callback(true) -- The subprocess exited without returning a result.
        end,
    }, { __index = App })
    check_app:start_update()
    assert(modal_message == "Update failed: Could not read GitHub release information.")
    assert(not check_app.busy and not check_app:package_progress_view())

    check_app.run_update_task = function() error("backend checks should never fork KOReader") end
    check_app.client.check_zenpm_update = function(_i, target)
        assert(target == "linux")
        return true, { operation_id = "123" }
    end
    local status = { status = "succeeded", update = { version = "1.7.5" } }
    check_app.client.package_operation = function(_i, id)
        assert(id == "123" and check_app:package_progress_view().detail == "Checking for update...")
        if status.status == "running" then now = now + 30 end
        return true, status
    end
    check_app:start_update()
    assert(not check_app.busy and not check_app:package_progress_view() and status_message == nil)
    assert(modal_message == "ZenPM is up to date.")

    local modals = require("ui/modals")
    local confirm, prompt = modals.confirm
    modals.confirm = function(text) prompt = text end
    check_app.daemon.plugin_version = function() return "1.7.4" end
    check_app:start_update()
    assert(prompt == "ZenPM update v1.7.5 is available. Update now?")
    modals.confirm = confirm
    status = { status = "failed", error = "Could not connect to GitHub" }
    check_app:start_update()
    assert(modal_message == "Update failed: Could not connect to GitHub")
    assert(not check_app.busy and not check_app:package_progress_view())
    status = { status = "running" }
    check_app:start_update()
    assert(modal_message:find("update check timed out", 1, true))
    assert(not check_app.busy and not check_app:package_progress_view())
    socket.gettime = saved_time
end

-- Exercise the real package poller. A queued self-update owns the last
-- queue position, and a Settings update has the same banner without a batch.
do (function()
    local ui = require("ui/uimanager")
    local schedule = ui.scheduleIn
    local tick
    ui.scheduleIn = function(_i, _j, callback) tick = callback end
    for _i, mode in ipairs({ "settings", "queue", "reinstall", "failure", "cancel", "current", "lost" }) do
        local tag = mode == "reinstall" and "v1.2.3" or nil
        local result, installed, scanned, restarted, cancelled
        local status = { status = "running", stage = "downloading", bytes_done = 1024, bytes_total = 4096 }
        local app = setmetatable({
            state = { beta_updates = true },
            daemon = {
                is_android = function() return false end,
                plugin_version = function() return "1.0" end,
                stop_standalone_backend = function() assert(installed) end,
            },
            client = {
                download_zenpm_update = function(_j, target, version, release, beta)
                    assert(target == "linux" and version == "1.0" and release == tag and beta)
                    return true, { operation_id = "42" }
                end,
                package_operation = function(_j, id)
                    assert(id == "42")
                    if not status then return false, "missing", 404 end
                    return true, status
                end,
                cancel_package_operation = function(_j, id)
                    assert(id == "42")
                    cancelled = true
                    return true, { status = "running", cancel_requested = true }
                end,
                scan_installed_plugins = function() scanned = true end,
            },
            start_backend_then_reload = function() restarted = true end,
            run_update_task = function(self, task, trap, callback)
                assert(next(trap) == nil)
                local banner = self:package_progress_view()
                assert(banner.detail == "Installing..." and not banner.cancellable)
                installed = true
                callback(true, task())
            end,
        }, { __index = App })
        if mode == "queue" or tag or mode == "cancel" then
            app.active_batch = { operations = { {}, { name = "ZenPM" } }, index = 2 }
        end
        status_message = nil
        app:apply_update(tag, function(...) result = { ... } end)
        assert(app.busy and not result and status_message == nil)
        tick()
        local banner = app:package_progress_view()
        assert(banner.percent == 25 and banner.fill == 0.25)
        assert(banner.detail == "Downloading · 1 KB of 4 KB")
        assert(banner.cancellable == (mode == "queue" or mode == "cancel"))
        assert(banner.title == (app.active_batch and "Queue 2/2: " or "")
            .. (tag and "Reinstalling ZenPM" or "Updating ZenPM"))
        if mode == "failure" then
            status = { status = "failed", error = "connection reset" }
        elseif mode == "lost" then
            status = nil
        elseif mode == "cancel" then
            app:cancel_package_progress()
            assert(cancelled)
            status = { status = "cancelled" }
        elseif mode == "current" then
            status = { status = "succeeded", update = { version = "up_to_date" } }
        else
            status = { status = "succeeded", update = { version = "1.2.3", archive = "zenpm-update-123.zip" } }
        end
        tick()
        assert(not app.busy and status_message == nil)
        assert(app.active_batch or not app:package_progress_view())
        if mode == "settings" or mode == "queue" or tag then
            assert(result[1] and result[2] == "1.2.3" and installed and scanned and restarted)
        else
            assert(not installed and not scanned and not restarted)
            assert(result[1] == (mode == "current"))
            assert((result[3] == true) == (mode == "cancel"))
        end
    end
    ui.scheduleIn = schedule
end)() end

local selected_zenpm_release
App.confirm_package_version({
    queue_self_reinstall = function(_i, _j, release)
        selected_zenpm_release = release
    end,
}, { id = "zenpm-koreader", installed = true }, "v1.2.3", "reinstall")
assert(selected_zenpm_release == "v1.2.3")

local scriptlet_install_action
App.perform_package_action({
    state = {},
    confirm_package_action = function(_i, _j, action) scriptlet_install_action = action end,
    prompt_default_package_version = function() error("scriptlets must not open the version picker") end,
}, scriptlet)
assert(scriptlet_install_action == "install")

do
    local selected_action
    local app = {
        state = { page = "installed", advanced = true },
        package_icon_file = function() return nil end,
        confirm_package_action = function(_i, _j, action) selected_action = action end,
    }
    for _i, platform in ipairs({ "kindle", "kindleforge" }) do
        local pkg = { id = "scriptlet", installed = true, platforms = { platform } }
        App.perform_package_action(app, pkg)
        assert(package_modify_callbacks.reinstall)
        assert(not package_modify_callbacks.downgrade)
        package_modify_callbacks.reinstall()
        assert(selected_action == "reinstall")
        App.show_queue_entry_modify(app, { pkg = pkg, action = "uninstall" })
        assert(package_modify_callbacks.reinstall)
        selected_action = nil
        package_modify_callbacks.reinstall()
        assert(selected_action == "reinstall")
        App.show_queue_entry_modify(app, { pkg = pkg, action = "reinstall" })
        assert(not package_modify_callbacks.reinstall)
    end
end

local wallpaper_install_action
App.perform_package_action({
    state = { direct_github = true },
    confirm_package_action = function(_i, _j, action) wallpaper_install_action = action end,
    prompt_default_package_version = function() error("wallpapers must not open the version picker") end,
}, {
    id = "wallpaper-clouds",
    category = "wallpapers",
    platforms = { "koreader" },
    versions_url = "https://example.test/versions.json",
    source = "https://github.com/example/wallpapers",
})
assert(wallpaper_install_action == "install")

local wallpaper_direct_github
App.run_package_action({
    state = { direct_github = true },
    client = {
        package_action = function(_i, _j, _k, _l, _m, direct_github)
            wallpaper_direct_github = direct_github
            return true
        end,
    },
    package_action_failure_stats = function() return 0 end,
    poll_package_action = function() end,
}, {
    id = "wallpaper-clouds",
    category = "wallpapers",
    source = "https://github.com/example/wallpapers",
}, "install")
assert(wallpaper_direct_github == false, tostring(wallpaper_direct_github))

local regular_zenpm_action
local ignored_updates_toggled = 0
App.perform_package_action({
    state = { page = "installed", active_tab = "installed", advanced = true },
    package_icon_file = function() return nil end,
    prompt_package_updates = function() ignored_updates_toggled = ignored_updates_toggled + 1 end,
    confirm_package_action = function(_i, _j, action) regular_zenpm_action = action end,
}, {
    id = "zenpm-koreader",
    name = "ZenPM",
    plugin_module = "zenpm",
    installed = true,
    update_available = true,
    platforms = { "koreader" },
    versions_url = "https://example.test/versions.json",
})
assert(package_modify_callbacks.info)
assert(package_modify_callbacks.update)
assert(not package_modify_callbacks.reinstall)
assert(package_modify_callbacks.toggle_updates)
assert(not package_modify_callbacks.updates_ignored)
assert(package_modify_callbacks.enable_disable)
assert(package_modify_callbacks.downgrade)
assert(package_modify_callbacks.uninstall)
package_modify_callbacks.update()
assert(regular_zenpm_action == "update")
package_modify_callbacks.toggle_updates()
assert(ignored_updates_toggled == 1)

local simple_update_action
App.perform_package_action({
    state = { page = "installed", active_tab = "installed", advanced = false },
    confirm_package_action = function(_i, _j, action) simple_update_action = action end,
}, {
    id = "reader",
    installed = true,
    update_available = true,
})
assert(simple_update_action == "update")

local queued_updates_toggled = 0
local removed_queued_updates = {}
local queue_modify_app = {
    state = { queue_running = false },
    package_icon_file = function() return nil end,
    prompt_package_updates = function(_i, _j, ignored_callback)
        queued_updates_toggled = queued_updates_toggled + 1
        ignored_callback()
        return true
    end,
    remove_queue_entry = function(_i, entry)
        table.insert(removed_queued_updates, entry)
        return false
    end,
    refresh = function() end,
}
local queued_update_entry = {
    action = "update",
    pkg = { id = "Reader", installed = true, update_available = true },
}
App.show_queue_entry_modify(queue_modify_app, queued_update_entry)
assert(package_modify_callbacks.remove_queue)
assert(package_modify_callbacks.toggle_updates)
assert(not package_modify_callbacks.updates_ignored)
package_modify_callbacks.toggle_updates()
assert(queued_updates_toggled == 1)
assert(removed_queued_updates[1] == queued_update_entry)

package_modify_callbacks = nil
local queued_self_update_entry = {
    action = "update",
    self_update = true,
    pkg = { id = "zenpm", name = "ZenPM", installed = true },
}
App.show_queue_entry_modify(queue_modify_app, queued_self_update_entry)
assert(package_modify_callbacks.remove_queue)
assert(package_modify_callbacks.toggle_updates)
assert(not package_modify_callbacks.updates_ignored)
package_modify_callbacks.toggle_updates()
assert(queued_updates_toggled == 2)
assert(removed_queued_updates[2] == queued_self_update_entry)

local ignored_refreshes = 0
local ignored_pkg = { id = "Reader", installed = true, update_available = true }
local ignored_requests = {}
local ignored_app = {
    state = {
        packages = { ignored_pkg },
    },
    client = {
        set_package_updates_ignored = function(_i, id, ignored)
            table.insert(ignored_requests, { id = id, ignored = ignored })
            return true
        end,
    },
    refresh = function() ignored_refreshes = ignored_refreshes + 1 end,
}
App.toggle_package_updates(ignored_app, ignored_pkg)
assert(ignored_pkg.update_ignored == true)
assert(ignored_requests[1].id == "Reader" and ignored_requests[1].ignored == true)
assert(App.installed_update_count(ignored_app) == 0)
App.toggle_package_updates(ignored_app, ignored_pkg)
assert(ignored_pkg.update_ignored == false)
assert(ignored_requests[2].id == "Reader" and ignored_requests[2].ignored == false)
assert(App.installed_update_count(ignored_app) == 1)
assert(ignored_refreshes == 2)

local prompted_updates = {}
local prompt_pkg = { id = "Reader", installed = true, update_available = true, latest_version = "1.1.0" }
local prompt_app = {
    set_package_updates_ignored = function(_i, pkg, ignored, ignored_version)
        table.insert(prompted_updates, { pkg = pkg, ignored = ignored, ignored_version = ignored_version })
        return true
    end,
}
local prompt_callbacks = 0
App.prompt_package_updates(prompt_app, prompt_pkg, function() prompt_callbacks = prompt_callbacks + 1 end)
assert(ignore_updates_prompt.pkg == prompt_pkg)
ignore_updates_prompt.ignore_version_callback()
assert(prompted_updates[1].ignored == false and prompted_updates[1].ignored_version == "1.1.0")
assert(prompt_callbacks == 1)
App.prompt_package_updates(prompt_app, prompt_pkg, function() prompt_callbacks = prompt_callbacks + 1 end)
ignore_updates_prompt.ignore_all_callback()
assert(prompted_updates[2].ignored == true and prompted_updates[2].ignored_version == nil)
assert(prompt_callbacks == 2)

local bulk_queued = {}
local bulk_queue_opened = 0
local bulk_asset_requests = 0
local bulk_app = {
    state = {
        queue_running = false,
        queue = {},
        packages = {
            { id = "ignored", installed = true, update_available = true, update_ignored = true },
            { id = "active", installed = true, update_available = true },
            { id = "wallpaper", category = "wallpapers", installed = true, update_available = true },
            { id = "solar", category = "iconpacks", installed = true, update_available = true,
                installed_assets = { "colour.zip", "mono.zip" },
                installed_asset_versions = { ["colour.zip"] = "1.0.0", ["mono.zip"] = "2.0.0" },
                installed_asset_updates = { ["colour.zip"] = true, ["mono.zip"] = false } },
        },
    },
    client = {
        get_package_assets = function()
            bulk_asset_requests = bulk_asset_requests + 1
            return true, {}
        end,
    },
    queue_package_action = function(_i, pkg, action, asset)
        table.insert(bulk_queued, pkg.id .. ":" .. action .. (asset and ":" .. asset or ""))
        return true
    end,
    show_queue = function() bulk_queue_opened = bulk_queue_opened + 1 end,
    refresh = function() end,
}
assert(App.installed_update_count(bulk_app) == 3)
-- Badge must not count updates the Installed list cannot show.
assert(App.installed_update_count({ state = { packages = {
    { id = "stale-pack", category = "iconpacks", installed = true, update_available = true,
        installed_assets = { "mono.zip" },
        installed_asset_versions = { ["mono.zip"] = "2.0.0" },
        installed_asset_updates = { ["mono.zip"] = false } },
    { id = "patches", category = "koreaderpatches", installed = true, update_available = true,
        installed_assets = { "a.lua", "b.lua" } },
} } }) == 1)
modal_message = nil
App.queue_all_updates(bulk_app)
assert(#bulk_queued == 3)
assert(bulk_queued[1] == "active:update")
assert(bulk_queued[2] == "wallpaper:update")
assert(bulk_queued[3] == "solar:update:colour.zip")
assert(bulk_asset_requests == 1)
assert(bulk_queue_opened == 1)
assert(modal_message == nil)

bulk_app.state.advanced = true
bulk_queue_opened = 0
bulk_queued = {}
App.queue_all_updates(bulk_app)
assert(#bulk_queued == 3)
assert(bulk_asset_requests == 2)
assert(bulk_queue_opened == 0)
assert(modal_message == "Added to Queue")

local reader_settings = {}
local pluginloader = require("pluginloader")
pluginloader._discover = function()
    return { { name = "zen_ui", path = "/tmp/zen_ui.koplugin" } }
end
_G.G_reader_settings = {
    readSetting = function(_i, key) return reader_settings[key] end,
    saveSetting = function(_i, key, value) reader_settings[key] = value end,
    flush = function() end,
}

do
local zen_background_saves = 0
local zen_home_rebuilds = 0
local zen_background_plugin = {
    path = "/tmp/zenos.koplugin",
    config = {},
    saveConfig = function() zen_background_saves = zen_background_saves + 1 end,
    _zen_shared = {
        home = { rebuildActive = function() zen_home_rebuilds = zen_home_rebuilds + 1 end },
    },
}
table.insert(pluginloader.loaded_plugins, zen_background_plugin)
local image_packages = {
    {
        id = "zen-ui",
        installed = true,
        platforms = { "koreader" },
        plugin_module = "zenos",
        plugin_module_aliases = { "zen_ui" },
    },
    {
        id = "mountain-view-grey",
        name = "Mountain View Grey",
        category = "wallpapers",
        installed = true,
        installed_asset = "mountain-view-grey.jpg",
    },
    {
        id = "books",
        name = "Books",
        category = "screensavers",
        installed = true,
        installed_asset = "books.png",
    },
    {
        id = "moonlight",
        name = "Moonlight",
        category = "screensavers",
        installed = true,
        installed_asset = "moonlight.jpg",
    },
}
local image_app = setmetatable({
    state = { packages = image_packages },
    daemon = { koreader_data_dir = function() return "/koreader" end },
}, { __index = App })

local image_prompt_done = false
local image_status_closes = status_close_count
image_app:perform_package_action(image_packages[2], function() image_prompt_done = true end)
assert(package_modify_callbacks.set_image)
package_modify_callbacks.set_image()
assert(modal_title == "Set Mountain View Grey as:")
assert(#modal_rows == 2)
assert(modal_rows[1].text == "Set as wallpaper" and modal_rows[2].text == "Set as screensaver")
assert(status_close_count == image_status_closes + 1)
modal_rows[1].callback()
assert(zen_background_plugin.config.library_background.enabled)
assert(zen_background_plugin.config.library_background.path
    == "/koreader/resources/wallpapers/mountain-view-grey.jpg")
assert(modal_message == "Wallpaper set successfully.")
assert(zen_background_saves == 1 and zen_home_rebuilds == 1 and image_prompt_done)
image_app:perform_package_action(image_packages[2])
assert(package_modify_callbacks.set_image)
package_modify_callbacks.set_image()
modal_rows[2].callback()
assert(reader_settings.screensaver_document_cover
    == "/koreader/resources/wallpapers/mountain-view-grey.jpg")
assert(modal_message == "Screensaver set successfully.")

image_app:perform_package_action(image_packages[3])
assert(package_modify_callbacks.set_image)
package_modify_callbacks.set_image()
modal_rows[1].callback()
assert(zen_background_plugin.config.library_background.path
    == "/koreader/resources/screensavers/books.png")
assert(modal_message == "Wallpaper set successfully.")
assert(zen_background_saves == 2 and zen_home_rebuilds == 2)

local reader_plugin = { id = "reader-plugin", installed = true, platforms = { "koreader" } }
local failed_image = {
    id = "failed-image",
    name = "Failed image",
    category = "screensavers",
    installed = false,
    installed_asset = "failed.jpg",
}
local image_update = {
    id = "image-update",
    name = "Image update",
    category = "screensavers",
    installed = true,
    installed_asset = "update.jpg",
}
local image_reinstall = {
    id = "image-reinstall",
    name = "Image reinstall",
    category = "screensavers",
    installed = true,
    installed_asset = "reinstall.jpg",
}
local image_entries = {
    { id = image_packages[2].id, action = "install", pkg = image_packages[2] },
    { id = image_packages[3].id, action = "install", pkg = image_packages[3] },
    { id = reader_plugin.id, action = "install", pkg = reader_plugin, prompt_restart = true },
    { id = image_packages[4].id, action = "install", pkg = image_packages[4] },
    { id = failed_image.id, action = "install", pkg = failed_image },
    { id = image_update.id, action = "update", pkg = image_update },
    { id = image_reinstall.id, action = "reinstall", pkg = image_reinstall },
}
local image_batch = {
    operations = image_entries,
    index = 1,
    succeeded = {},
    failed = {},
    settings_cleanup = {},
    image_installs = {},
    prompt_restart = false,
}
local image_operations = {}
local image_batch_finished = false
image_app.run_package_action = function(_i, pkg, action, _j, _k, options)
    table.insert(image_operations, pkg.id .. ":" .. action)
    options.on_result(pkg ~= failed_image, pkg == failed_image and "download failed" or nil)
end
image_app.remove_queue_entry = function() end
image_app.finish_queue_batch = function() image_batch_finished = true end
modal_title = nil
App.run_next_queue_operation(image_app, image_batch)
assert(image_batch_finished and #image_operations == #image_entries and modal_title == nil)
assert(#image_batch.image_installs == 3)
assert(image_batch.image_installs[1] == "mountain-view-grey")
assert(image_batch.image_installs[2] == "books")
assert(image_batch.image_installs[3] == "moonlight")
assert(#image_batch.failed == 1 and image_batch.failed[1].entry.pkg == failed_image)
assert(image_batch.prompt_restart)

image_app.run_package_action = nil
image_app.remove_queue_entry = nil
image_app.finish_queue_batch = nil
image_app.refresh_queue_package_state = function() end
image_app.refresh = function() end
image_app.close_queue = function() end
image_app.reload_current_page = function() end
image_app.state.packages = {
    image_packages[1], image_packages[2], image_packages[3], image_packages[4],
    reader_plugin, image_update, image_reinstall,
}
image_app.state.queue_running = true
restart_message = nil
modal_title = nil
App.finish_queue_batch(image_app, image_batch)
assert(modal_title == "Set Mountain View Grey as the ZenOS library background?")
modal_options.cancel_callback()
assert(modal_title == "Choose a KOReader sleep screen")
assert(#modal_rows == 2 and modal_rows[1].text == "Books" and modal_rows[2].text == "Moonlight")
reader_settings.screensaver_img_background = "black"
modal_rows[2].callback()
assert(reader_settings.screensaver_type == "document_cover")
assert(reader_settings.screensaver_document_cover == "/koreader/resources/screensavers/moonlight.jpg")
assert(reader_settings.screensaver_img_background == "black")
assert(restart_message:find("Queue completed: 6 succeeded, 1 failed.", 1, true))
assert(not image_app.state.queue_running)

local screensaver_cancelled = false
image_app:prompt_installed_images({ "books", "moonlight" }, function()
    screensaver_cancelled = true
end)
assert(modal_title == "Choose a KOReader sleep screen")
modal_options.cancel_callback()
assert(screensaver_cancelled)

table.remove(pluginloader.loaded_plugins)
image_app.state.packages = { image_packages[3] }
local screensaver_without_zen = false
image_app:perform_package_action(image_packages[3], function()
    screensaver_without_zen = true
end)
assert(package_modify_callbacks.set_image)
package_modify_callbacks.set_image()
assert(modal_title == "Set Books as:")
assert(#modal_rows == 1 and modal_rows[1].text == "Set as screensaver")
local original_io_open = io.open
io.open = function(path, mode)
    assert(path == "/koreader/resources/screensavers/books.png" and mode == "rb")
    return {
        read = function(_i, count)
            assert(count == 26)
            return "\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\0\1\0\0\0\1\8\6"
        end,
        close = function() end,
    }
end
modal_rows[1].callback()
io.open = original_io_open
assert(screensaver_without_zen)
assert(reader_settings.screensaver_document_cover == "/koreader/resources/screensavers/books.png")
assert(reader_settings.screensaver_img_background == "none")
assert(modal_message == "Screensaver set successfully.")
image_app:perform_package_action(image_packages[3])
assert(not package_modify_callbacks.set_image)

local apply_error_acknowledged = false
image_app.apply_installed_image = function() return false, "save failed" end
modal_message = nil
image_app:prompt_installed_image_target(image_packages[3], function()
    apply_error_acknowledged = true
end)
modal_rows[1].callback()
assert(modal_message == "Could not set screensaver: save failed")
assert(apply_error_acknowledged)

apply_error_acknowledged = false
image_app:prompt_installed_image(image_packages[3], function()
    apply_error_acknowledged = true
end)
modal_rows[1].callback()
assert(modal_title == "Could not apply image: save failed")
assert(#modal_rows == 1 and modal_rows[1].text == "Continue" and modal_options.show_cancel == false)
modal_rows[1].callback()
assert(apply_error_acknowledged)
image_app.apply_installed_image = nil

local skipped_wallpaper = 0
local function expect_wallpaper_skipped(packages)
    image_app.state.packages = packages
    modal_title = nil
    image_app:prompt_installed_images({ "mountain-view-grey" }, function()
        skipped_wallpaper = skipped_wallpaper + 1
    end)
    assert(modal_title == nil)
end
expect_wallpaper_skipped({ image_packages[2] }) -- ZenOS is absent.
expect_wallpaper_skipped({ image_packages[1], image_packages[2] }) -- ZenOS is not loaded yet.
table.insert(pluginloader.loaded_plugins, zen_background_plugin)
reader_settings.plugins_disabled = { zen_ui = true }
expect_wallpaper_skipped({ image_packages[1], image_packages[2] }) -- ZenOS is disabled.
reader_settings.plugins_disabled = nil
expect_wallpaper_skipped({ image_packages[2] }) -- ZenOS is being uninstalled.
image_packages[2].installed = false
expect_wallpaper_skipped({ image_packages[1], image_packages[2] }) -- Wallpaper is no longer installed.
image_packages[2].installed = true
assert(skipped_wallpaper == 5)
table.remove(pluginloader.loaded_plugins)

device_supports_screensaver = false
image_app.state.packages = image_packages
table.insert(pluginloader.loaded_plugins, zen_background_plugin)
reader_settings.screensaver_document_cover = nil
local applied, unsupported_error = image_app:apply_installed_image(image_packages[3], "screensavers")
assert(not applied and unsupported_error == "This device does not support screensavers.")
assert(reader_settings.screensaver_document_cover == nil)
local fallback_done = false
assert(image_app:prompt_installed_image(image_packages[3], function() fallback_done = true end))
assert(modal_title == "This device does not support screensavers.")
assert(#modal_rows == 1 and modal_rows[1].text == "Set as wallpaper")
modal_rows[1].callback()
assert(zen_background_plugin.config.library_background.path == "/koreader/resources/screensavers/books.png")
assert(modal_message == "Wallpaper set successfully." and fallback_done)

image_app:prompt_installed_image_target(image_packages[3])
assert(modal_title == "This device does not support screensavers.")
assert(#modal_rows == 1 and modal_rows[1].text == "Set as wallpaper")
image_app:prompt_installed_image_target(image_packages[2])
assert(modal_title == "This device does not support screensavers.")
assert(#modal_rows == 1 and modal_rows[1].text == "Set as wallpaper")
image_app:prompt_installed_images({ "books", "moonlight" })
assert(modal_title == "This device does not support screensavers. Set one as wallpaper instead:")
assert(#modal_rows == 2 and modal_rows[2].text == "Moonlight")
modal_rows[2].callback()
assert(zen_background_plugin.config.library_background.path == "/koreader/resources/screensavers/moonlight.jpg")

table.remove(pluginloader.loaded_plugins)
fallback_done = false
image_app.state.packages = { image_packages[3], image_packages[4] }
image_app:prompt_installed_image(image_packages[3], function() fallback_done = true end)
assert(modal_title == "This device does not support screensavers.")
assert(#modal_rows == 1 and modal_rows[1].text == "Continue" and modal_options.show_cancel == false)
modal_rows[1].callback()
assert(fallback_done)
fallback_done = false
image_app:prompt_installed_images({ "books", "moonlight" }, function() fallback_done = true end)
assert(modal_title == "This device does not support screensavers.")
assert(#modal_rows == 1 and modal_rows[1].text == "Continue")
modal_rows[1].callback()
assert(fallback_done)
device_supports_screensaver = true
end

local toggle_done = false
modal_message = nil
modal_seconds = nil
restart_message = nil
restart_callback = nil
App.toggle_enable({
    package_disabled = function() return false end,
    restart_koreader = App.restart_koreader,
}, {
    id = "zen-ui",
    name = "ZenOS",
    plugin_module = "zenos",
    plugin_module_aliases = { " zen_ui.koplugin ", "zen_ui" },
}, "plugin", function()
    toggle_done = true
end)
assert(reader_settings.plugins_disabled.zen_ui == true)
assert(reader_settings.plugins_disabled.zenos == nil)
assert(restart_message == "Restart KOReader to apply the changes.")
assert(modal_message == nil)
assert(modal_seconds == nil)
assert(toggle_done)
assert(type(restart_callback) == "function")
restart_actions = {}
status_message = nil
queued_ticks = {}
restart_callback()
assert(status_message == "Restarting...")
assert(restart_actions[1] == "paint")
assert(restart_actions[2] == nil)
assert(#queued_ticks == 1)
table.remove(queued_ticks, 1)()
assert(restart_actions[2] == nil)
assert(#queued_ticks == 1)
table.remove(queued_ticks, 1)()
assert(restart_actions[2] == "Restart")
assert(settings.reopen_after_restart == false)
queued_ticks = nil
restart_actions = {}
App.restart_koreader({}, true)
assert(settings.reopen_after_restart == true)
assert(App.consume_reopen_after_restart())
assert(settings.reopen_after_restart == false)
assert(not App.consume_reopen_after_restart())
_G.G_reader_settings = nil

local queued_operations
local queue_app = {
    state = {
        queue = {
            { name = "Install", action = "install" },
            { name = "ZenPM", action = "update", self_update = true },
            { name = "Uninstall", action = "uninstall" },
        },
    },
    queue_count = function(self) return #self.state.queue end,
    confirm_queue = App.confirm_queue,
    prepare_queue_assets = function(_i, operations)
        queued_operations = operations
    end,
    refresh = function() end,
}
network_connected = false
App.confirm_queue(queue_app)
assert(not queue_app.state.queue_running and type(network_retry_callback) == "function")
network_connected = true
network_retry_callback()
assert(queue_app.state.queue_running)
assert(queued_operations[1].name == "Uninstall")
assert(queued_operations[2].name == "Install")
assert(queued_operations[3].name == "ZenPM")

assert(App.queue_result_text({}, {
    succeeded = {},
    failed = {
        { entry = { name = "Reader" }, detail = "download failed" },
    },
}) == "Queue completed: 0 succeeded, 1 failed.\n\nReader: download failed")

local queued_self_entry = { name = "ZenPM", self_update = true }
local queued_self_batch = {
    operations = { queued_self_entry },
    index = 1,
    succeeded = {},
    failed = {},
}
local queued_self_completed = false
local queued_self_app = {
    apply_update = function(_i, callback) callback(true, "1.2.3") end,
    remove_queue_entry = function(_i, entry) assert(entry == queued_self_entry) end,
    run_next_queue_operation = function(_i, batch)
        queued_self_completed = batch.index == 2
    end,
}
App.run_next_queue_operation(queued_self_app, queued_self_batch)
assert(#queued_self_batch.succeeded == 1)
assert(queued_self_batch.prompt_restart)
assert(queued_self_completed)

local queued_reinstall_entry = {
    name = "ZenPM",
    pkg = { id = "zenpm-koreader" },
    self_reinstall = true,
    release = "v1.2.3",
}
local queued_reinstall_batch = {
    operations = { queued_reinstall_entry },
    index = 1,
    succeeded = {},
    failed = {},
}
local uninstall_started = false
local reinstalled_release
local queued_reinstall_complete = false
App.run_next_queue_operation({
    run_package_action = function(_i, _j, action, _k, _l, opts)
        assert(action == "uninstall")
        uninstall_started = true
        opts.on_result(true)
    end,
    apply_update = function(_i, release, callback)
        assert(uninstall_started)
        reinstalled_release = release
        callback(true, "1.2.3")
    end,
    remove_queue_entry = function(_i, entry) assert(entry == queued_reinstall_entry) end,
    run_next_queue_operation = function(_i, batch)
        queued_reinstall_complete = batch.index == 2
    end,
}, queued_reinstall_batch)
assert(reinstalled_release == "v1.2.3")
assert(#queued_reinstall_batch.succeeded == 1)
assert(queued_reinstall_batch.prompt_restart)
assert(queued_reinstall_complete)

local local_plugin_entry = App.queue_entry_for({
    state = {},
}, {
    id = "local-plugin",
    name = "local-plugin",
    installed = true,
    platforms = { "koreader" },
}, "uninstall")
assert(type(local_plugin_entry.settings_deleter) == "function")

-- A stalled backend must use short probes and leave the queue waiting for
-- the existing operation, then complete it when the backend responds again.
do
    local responding = false
    local completed = false
    local next_poll
    local polling_app = setmetatable({
        busy = true,
        state = {},
        client = {
            get_log = function(_i, _j, timeout)
                assert(timeout and timeout.total <= 1)
                return responding, ""
            end,
            list_packages = function(_i, _j, _k, _l, _m, timeout)
                assert(timeout and timeout.total <= 1)
                if not responding then return false, "timeout" end
                return true, {{ id = "zlibrary-2", installed = true, installed_version = "1.0.49" }}
            end,
        },
    }, { __index = App })
    polling_app.poll_package_action = function(_i, op, attempt)
        next_poll = function() App.poll_package_action(polling_app, op, attempt) end
    end
    App.poll_package_action(polling_app, {
        id = "zlibrary-2", action = "update", target_version = "1.0.49",
        on_result = function(ok) assert(ok); completed = true end,
    }, 1)
    assert(polling_app.busy and next_poll and not completed)
    responding = true
    next_poll()
    assert(completed and not polling_app.busy)
end

App.poll_package_action({
    busy = true,
    package_action_failure_detail = function() return nil end,
    load_packages = function() return true, {} end,
    package_action_succeeded = function() return true end,
    patch_action_succeeded_from_db = function() return false end,
}, {
    id = "local-plugin",
    name = "local-plugin",
    action = "uninstall",
    was_installed = true,
    prompt_restart = false,
    settings_deleter = local_plugin_entry.settings_deleter,
}, 1)
assert(plugin_settings_prompt:find("Remove plugin settings?", 1, true))
assert(local_plugin_cleanup_calls == 1)

local plugin_poll_op
App.run_package_action({
    package_action_failure_stats = function() return 0 end,
    client = {
        package_action = function(_i, id, action)
            assert(id == "zen-ui" and action == "install")
            return true, { operation_id = "op-42" }
        end,
    },
    poll_package_action = function(_i, op, attempt)
        plugin_poll_op = op
        assert(attempt == 1)
    end,
}, {
    id = "zen-ui",
    name = "ZenOS",
    installed = true,
    latest_version = "3.0.0-beta26",
    platforms = { "koreader" },
}, "update")
assert(plugin_poll_op.is_plugin)
assert(plugin_poll_op.operation_id == "op-42")

-- New backends expose a definitive lightweight operation result, avoiding a
-- full package-list and log read on every poll.
do
    local statuses = { "running", "succeeded" }
    local status_calls = 0
    local load_calls = 0
    local next_poll
    local result
    local operation_app = setmetatable({
        busy = true,
        state = {},
        client = {
            package_operation = function(_i, id, timeout)
                assert(id == "op-42" and timeout.total <= 1)
                status_calls = status_calls + 1
                return true, { status = statuses[status_calls] }
            end,
        },
        load_packages = function()
            load_calls = load_calls + 1
            return true, {{ id = "reader", installed = true, installed_version = "6.5.0" }}
        end,
        package_action_failure_detail = function() error("log polling should not run") end,
    }, { __index = App })
    operation_app.poll_package_action = function(_i, op, attempt)
        next_poll = function() App.poll_package_action(operation_app, op, attempt) end
    end
    App.poll_package_action(operation_app, {
        id = "reader", name = "Reader", action = "update", operation_id = "op-42",
        target_version = "6.5.1", on_result = function(ok, detail) result = { ok, detail } end,
    }, 1)
    assert(status_calls == 1 and load_calls == 0 and next_poll)
    next_poll()
    assert(status_calls == 2 and load_calls == 1)
    assert(result[1] == true and result[2] == nil and not operation_app.busy)
end

do
    local result
    App.poll_package_action({
        busy = true,
        client = {
            package_operation = function()
                return true, { status = "failed", error = "connection reset" }
            end,
        },
        package_action_failure_detail = function() error("log polling should not run") end,
        load_packages = function() error("package list should not load") end,
    }, {
        id = "reader", name = "Reader", action = "update", operation_id = "op-failed",
        on_result = function(ok, detail) result = { ok, detail } end,
    }, 1)
    assert(result[1] == false and result[2] == "connection reset")
end

local recovery_scan_calls = 0
local recovery_load_calls = 0
local recovery_result
local recovery_app = {
    busy = true,
    client = {
        scan_installed_plugins = function()
            recovery_scan_calls = recovery_scan_calls + 1
            return true
        end,
    },
    package_action_failure_detail = function() return nil end,
    load_packages = function()
        recovery_load_calls = recovery_load_calls + 1
        return true, {{
            id = "zen-ui",
            installed = true,
            installed_version = recovery_load_calls == 1 and "3.0.0-beta20" or "3.0.0-beta26",
        }}
    end,
    package_action_succeeded = App.package_action_succeeded,
    patch_action_succeeded_from_db = function() return false end,
    recover_interrupted_plugin_action = App.recover_interrupted_plugin_action,
}
App.poll_package_action(recovery_app, {
    id = "zen-ui",
    name = "ZenOS",
    action = "update",
    is_plugin = true,
    target_version = "3.0.0-beta26",
    on_result = function(ok, detail) recovery_result = { ok, detail } end,
}, 20)
assert(recovery_scan_calls == 1)
assert(recovery_load_calls == 2)
assert(recovery_result[1] == true and recovery_result[2] == nil)
assert(not recovery_app.busy)
assert(not App.package_action_succeeded({}, {
    action = "update", target_version = "3.3.0-beta1",
}, { installed = true, installed_version = "3.3.0-alpha9" }))
assert(not App.package_action_succeeded({}, {
    action = "update", target_version = "3.3.0-alpha9",
}, { installed = true, installed_version = "3.3.0-beta1" }))

-- Older backends must not count an existing stable build as a completed alpha install.
do
    for _i, action in ipairs({ "install", "update", "downgrade", "reinstall" }) do
        local op = { action = action, target_version = "4.0.0-alpha16" }
        assert(not App.package_action_succeeded({}, op, {
            installed = true, installed_version = "4.0.0",
        }))
        assert(App.package_action_succeeded({}, op, {
            installed = true, installed_version = "v4.0.0-alpha16",
        }))
    end
    for _i, outcome in ipairs({ "success", "timeout" }) do
        local finished, next_poll, result
        local failure = "versions request: context deadline exceeded"
        local polling_app = setmetatable({
            busy = true,
            client = {
                get_log = function()
                    return true, finished and outcome == "timeout"
                        and ("ERR Package zen-ui install failed: " .. failure) or ""
                end,
            },
            load_packages = function()
                return true, {{ id = "zen-ui", installed = true,
                    installed_version = finished and outcome == "success" and "4.0.0-alpha16" or "4.0.0" }}
            end,
        }, { __index = App })
        polling_app.poll_package_action = function(_j, op, attempt)
            next_poll = function() App.poll_package_action(polling_app, op, attempt) end
        end
        App.poll_package_action(polling_app, {
            id = "zen-ui", name = "ZenOS", action = "update", target_version = "4.0.0-alpha16",
            on_result = function(ok, detail) result = { ok, detail } end,
        }, 1)
        assert(polling_app.busy and next_poll and not result)
        finished = true
        next_poll()
        assert(not polling_app.busy and result[1] == (outcome == "success"))
        assert(result[2] == (outcome == "timeout" and failure or nil))
    end
end

local zenfm_companion_updates = 0
table.insert(pluginloader.loaded_plugins, {
    path = "/tmp/zenfm.koplugin",
    daemon = {
        open_android = function(_i, action)
            assert(action == "update")
            zenfm_companion_updates = zenfm_companion_updates + 1
            return true
        end,
    },
})
local zenfm_update_result
App.poll_package_action({
    busy = true,
    daemon = { is_android = function() return true end },
    package_action_failure_detail = function() return nil end,
    load_packages = function()
        return true, {{ id = "zenfm", installed = true, installed_version = "1.2.3" }}
    end,
    package_action_succeeded = function() return true end,
    patch_action_succeeded_from_db = function() return false end,
}, {
    id = "zenfm",
    name = "ZenFM",
    action = "update",
    on_result = function(ok, detail) zenfm_update_result = { ok, detail } end,
}, 1)
assert(zenfm_companion_updates == 1)
assert(zenfm_update_result[1] == true and zenfm_update_result[2] == nil)

local failed_scan_calls = 0
local failed_result
App.poll_package_action({
    busy = true,
    client = {
        scan_installed_plugins = function()
            failed_scan_calls = failed_scan_calls + 1
            return true
        end,
    },
    package_action_failure_detail = function() return "backend failure" end,
}, {
    id = "zen-ui",
    name = "ZenOS",
    action = "update",
    is_plugin = true,
    target_version = "3.0.0-beta26",
    on_result = function(ok, detail) failed_result = { ok, detail } end,
}, 20)
assert(failed_scan_calls == 0)
assert(failed_result[1] == false and failed_result[2] == "backend failure")

local non_plugin_scan_calls = 0
local non_plugin_result
App.poll_package_action({
    busy = true,
    client = {
        scan_installed_plugins = function()
            non_plugin_scan_calls = non_plugin_scan_calls + 1
            return true
        end,
    },
    package_action_failure_detail = function() return nil end,
    load_packages = function() return true, {} end,
    package_action_succeeded = function() return false end,
    patch_action_succeeded_from_db = function() return false end,
    recover_interrupted_plugin_action = App.recover_interrupted_plugin_action,
}, {
    id = "example",
    name = "Example",
    action = "update",
    is_plugin = false,
    target_version = "2.0.0",
    on_result = function(ok, detail) non_plugin_result = { ok, detail } end,
}, 20)
assert(non_plugin_scan_calls == 0)
assert(non_plugin_result[1] == false)

local legacy_cleanup_calls = 0
local legacy_loaded = {
    path = "/tmp/zen_ui.koplugin",
    deletePluginSettings = function() legacy_cleanup_calls = legacy_cleanup_calls + 1 end,
}
table.insert(pluginloader.loaded_plugins, legacy_loaded)
local legacy_entry = App.queue_entry_for({ state = {} }, {
    id = "zen-ui",
    name = "ZenOS",
    installed = true,
    platforms = { "koreader" },
    plugin_module = "zenos",
    plugin_module_aliases = { "zen_ui" },
}, "uninstall")
assert(type(legacy_entry.settings_deleter) == "function")
legacy_entry.settings_deleter()
assert(legacy_cleanup_calls == 1)

-- Queuing an uninstall must never execute the plugin's main.lua. A disabled
-- plugin that hooks KOReader at file scope would come alive in this session.
do (function()
    local dir = os.tmpname()
    os.remove(dir)
    dir = dir .. ".koplugin"
    assert(os.execute("mkdir " .. require("zenpm_util").sh_quote(dir)) == 0)
    local main = assert(io.open(dir .. "/main.lua", "w"))
    main:write("_G.__zenpm_test_plugin_main_ran = true\n"
        .. "return { deletePluginSettings = function() end }\n")
    main:close()
    local name = dir:match("([^/]+)%.koplugin$")
    local pkg = {
        id = name, name = name, installed = true,
        platforms = { "koreader" }, plugin_module = name,
    }
    local previous_discover = pluginloader._discover
    pluginloader._discover = function()
        return { { name = name, path = dir, disabled = true } }
    end

    local disabled_entry = App.queue_entry_for({ state = {} }, pkg, "uninstall")
    assert(not rawget(_G, "__zenpm_test_plugin_main_ran"),
        "queuing an uninstall executed the plugin's main.lua")
    assert(disabled_entry.settings_deleter == nil)

    -- Enabled but not instantiated in this UI (reader-only plugin while in the
    -- file manager): KOReader already holds the module, so its cleanup is
    -- offered without loading anything again.
    local module_cleanup_calls = 0
    pluginloader.enabled_plugins = { {
        name = name, path = dir,
        deletePluginSettings = function() module_cleanup_calls = module_cleanup_calls + 1 end,
    } }
    local module_entry = App.queue_entry_for({ state = {} }, pkg, "uninstall")
    assert(type(module_entry.settings_deleter) == "function")
    module_entry.settings_deleter()
    assert(module_cleanup_calls == 1)
    assert(not rawget(_G, "__zenpm_test_plugin_main_ran"))

    pluginloader.enabled_plugins = nil
    pluginloader._discover = previous_discover
    os.remove(dir .. "/main.lua")
    os.remove(dir)
end)() end

local zenos_save_calls = 0
local zenos = {
    path = "/tmp/zenos.koplugin",
    config = { library_font = { font_face = "/tmp/fonts/example/Custom.ttf" } },
    saveConfig = function() zenos_save_calls = zenos_save_calls + 1 end,
}
local legacy_zen = {
    path = "/tmp/zen_ui.koplugin",
    config = { library_font = { font_face = "/tmp/fonts/example/Legacy.ttf" } },
}
table.insert(pluginloader.loaded_plugins, zenos)
table.insert(pluginloader.loaded_plugins, legacy_zen)
local deferred_font
App.run_package_action({
    package_action_failure_stats = function() return {} end,
    defer_font_uninstall = function(_i, pkg) deferred_font = pkg end,
}, {
    id = "font-example",
    name = "Example Font",
    category = "fonts",
}, "uninstall")
assert(deferred_font and deferred_font.id == "font-example")
assert(zenos.config.library_font.font_face == "default")
assert(zenos_save_calls == 1)
assert(legacy_zen.config.library_font.font_face == "/tmp/fonts/example/Legacy.ttf")

local release_requests = 0
local release_app = {
    state = {
        beta_updates = true,
        current_package = {
            id = "reader",
            prerelease_notes_url = "https://repo.example/reader/PRERELEASE_NOTES.md",
            prerelease_version = "v2.0-beta",
        },
        details_tab = "readme",
        release_notes_cache = {},
    },
    client = {
        get_package_release_notes = function(_i, _j, prerelease)
            release_requests = release_requests + 1
            assert(prerelease)
            return true, {
                release_notes = "Beta notes",
                version = "v2.0-beta",
                release_notes_base_url = "https://repo.example/reader/",
                release_notes_image_base_url = "https://github.com/owner/reader/raw/HEAD/",
            }
        end,
    },
    load_package_release_notes = App.load_package_release_notes,
    reset_scroll = function() end,
    refresh = function() end,
}
App.set_package_details_tab(release_app, "release_notes")
assert(release_app.state.details_tab == "release_notes")
assert(release_app.state.current_package.release_notes == "Beta notes")
assert(release_app.state.current_package.release_notes_tag == "v2.0-beta")
assert(release_app.state.current_package.release_notes_base_url == "https://repo.example/reader/")
App.set_package_details_tab(release_app, "readme")
App.set_package_details_tab(release_app, "release_notes")
assert(release_requests == 1)

release_app.state.beta_updates = false
release_app.state.alpha_updates = true
release_app.state.release_notes_cache = {}
App.set_package_details_tab(release_app, "readme")
App.set_package_details_tab(release_app, "release_notes")
assert(release_app.state.details_tab == "release_notes")
assert(release_requests == 2)
assert(release_app.state.current_package.release_notes == "Beta notes")

local selected_category
local category_app = {
    state = {
        filters = { installed = "" },
        installed_packages = {},
    },
    set_installed_category_filter = function(_i, value)
        selected_category = value
    end,
}
App.prompt_installed_category_filter(category_app)
assert(modal_title == "Filter by category")
assert(#modal_rows == 5)
assert(modal_rows[1].text == "All categories")
assert(modal_rows[2].text == "Fonts (2)")
modal_rows[2].callback()
assert(selected_category == "fonts")

local android_stops = 0
local closing_app = {
    backend_ready = true,
    daemon = {
        is_android = function() return true end,
        stop_standalone_backend = function() android_stops = android_stops + 1 end,
    },
    restore_koreader_exit = function() end,
}
App.close(closing_app)
assert(android_stops == 1)
assert(not closing_app.backend_ready)

local readerbackdrop_requests = {}
local readerbackdrop_reloads = 0
local readerbackdrop_repaints = #restart_actions
local readerbackdrop_app = {
    state = {
        page = "category_details",
        current_category = { id = "screensavers" },
        filters = { category = "forest" },
        readerbackdrop = { enabled = true, page = 1, query = "forest", tag = "minimalist", loaded_tag = "minimalist", loading = false },
        packages = {},
    },
    client = {
        load_readerbackdrop = function(_i, page, query, tag, sort_by)
            assert(#restart_actions == readerbackdrop_repaints + 1
                and restart_actions[#restart_actions] == "paint")
            table.insert(readerbackdrop_requests, { page = page, query = query, tag = tag, sort_by = sort_by })
            return true, { page = page, total = 2083, total_pages = 3, package_ids = { "readerbackdrop-page" .. page } }
        end,
    },
    has_readerbackdrop = App.has_readerbackdrop,
    readerbackdrop_query = App.readerbackdrop_query,
    load_readerbackdrop_page = App.load_readerbackdrop_page,
    load_packages = function()
        return true, { { id = "forest", repo = "ReaderBackdrop" } }
    end,
    reload_current_page = function() readerbackdrop_reloads = readerbackdrop_reloads + 1 end,
}
assert(App.load_more_readerbackdrop(readerbackdrop_app))
assert(readerbackdrop_requests[1].page == 2 and readerbackdrop_requests[1].query == "forest")
assert(readerbackdrop_requests[1].tag == "minimalist")
assert(readerbackdrop_app.state.readerbackdrop.page == 2 and readerbackdrop_reloads == 1)
assert(readerbackdrop_app.state.readerbackdrop.total == 2083)
readerbackdrop_app.state.current_category.id = "wallpapers"
readerbackdrop_app.state.filters.category = ""
readerbackdrop_repaints = #restart_actions
assert(App.load_more_readerbackdrop(readerbackdrop_app))
assert(readerbackdrop_requests[2].page == 1 and readerbackdrop_requests[2].query == ""
    and readerbackdrop_requests[2].tag == "zen-wallpaper")
assert(readerbackdrop_app.state.readerbackdrop.wallpaper_total == 2083)
readerbackdrop_app.state.sorts = { category = "published_at_desc" }
readerbackdrop_repaints = #restart_actions
assert(App.load_more_readerbackdrop(readerbackdrop_app))
assert(readerbackdrop_requests[3].page == 1 and readerbackdrop_requests[3].sort_by == "createdAt")
assert(readerbackdrop_app.state.readerbackdrop.package_ids["readerbackdrop-page1"]
    and not readerbackdrop_app.state.readerbackdrop.package_ids["readerbackdrop-page2"])
readerbackdrop_repaints = #restart_actions
assert(App.load_more_readerbackdrop(readerbackdrop_app))
assert(readerbackdrop_requests[4].page == 2 and readerbackdrop_app.state.readerbackdrop.package_ids["readerbackdrop-page2"])
assert(not App.load_readerbackdrop_page(readerbackdrop_app, 4, ""))
readerbackdrop_app.state.sorts.category = "published_at_asc"
readerbackdrop_repaints = #restart_actions
assert(App.load_more_readerbackdrop(readerbackdrop_app))
assert(readerbackdrop_requests[5].page == 1 and readerbackdrop_requests[5].sort_by == "oldest")
-- A page whose package list fails stays unloaded: Load more asks for it again.
readerbackdrop_app.load_packages = function() return false, nil, "offline" end
readerbackdrop_repaints = #restart_actions
assert(not App.load_more_readerbackdrop(readerbackdrop_app) and modal_message == "Could not load packages: offline")
assert(readerbackdrop_requests[6].page == 2 and readerbackdrop_app.state.readerbackdrop.page == 1
    and not readerbackdrop_app.state.readerbackdrop.package_ids["readerbackdrop-page2"])
readerbackdrop_app.load_packages = function() return true, {} end
readerbackdrop_repaints = #restart_actions
assert(App.load_more_readerbackdrop(readerbackdrop_app))
assert(readerbackdrop_requests[7].page == 2 and readerbackdrop_app.state.readerbackdrop.page == 2
    and readerbackdrop_app.state.readerbackdrop.package_ids["readerbackdrop-page2"])

do (function()
    -- Tags and collections are paged and searched by the backend, in its order.
    local packages = {
        { id = "old", name = "Old", category = "screensavers", repo = "ReaderBackdrop", tags = { "quote" }, published_at = "2026-09-01T00:00:00Z" },
        { id = "new", name = "New", category = "screensavers", repo = "ReaderBackdrop", tags = { "quote" }, published_at = "2026-10-01T00:00:00Z" },
        { id = "unrelated", name = "Unrelated", category = "screensavers", repo = "ReaderBackdrop" },
        { id = "wallpaper", name = "Wallpaper", category = "wallpapers", repo = "ReaderBackdrop" },
    }
    local tag_requests, collection_requests, image_requests = {}, {}, {}
    local browser = App:new({})
    assert(browser.state.sorts.readerbackdrop == "count")
    browser.ensure_backend = function() return true end
    browser.set_loading = function() end
    browser.clear_status = function() end
    browser.refresh = function() end
    browser.load_packages = function() return true, packages end
    local function fetch_tags(_i, page, query, sort_by)
        table.insert(tag_requests, { page = page, query = query, sort_by = sort_by })
        if query == "quo" then return true, { tags = { { name = "quote", imageCount = 12 } }, page = 1, total_pages = 1 } end
        if page == 1 then
            return true, { tags = { { name = "black and white", imageCount = 40 }, { name = "quote", imageCount = 12 } },
                page = 1, total_pages = 2 }
        end
        return true, { tags = { { name = "quote" }, { name = "Zen-Wallpaper", imageCount = 10 }, { name = "zebra", imageCount = 2 } },
            page = 2, total_pages = 2 }
    end
    local function fetch_collections(_i, page, query, sort_by)
        table.insert(collection_requests, { page = page, query = query, sort_by = sort_by })
        if query == "none" then return true, { collections = {}, page = 1, total_pages = 0 } end
        if page == 2 then
            return true, { collections = { { id = "sketches", name = "Sketches", imageCount = 5 } }, page = 2, total_pages = 2 }
        end
        return true, { collections = { { id = "library", name = "Library", imageCount = 3 }, { id = "", name = "Broken" } },
            page = 1, total_pages = query == "" and 1 or 2 }
    end
    browser.client = {
        readerbackdrop_tags = fetch_tags,
        readerbackdrop_collections = fetch_collections,
        load_readerbackdrop = function(_i, page, query, tag, sort_by, collection)
            table.insert(image_requests, { page = page, query = query, tag = tag, sort_by = sort_by, collection = collection })
            if tag == "zen-wallpaper" then
                assert(collection == "")
                return true, { page = 1, total = 1, total_pages = 1, package_ids = { "wallpaper" } }
            end
            if collection == "library" then
                return true, { page = page, total = 3, total_pages = 2,
                    package_ids = page == 1 and { "old" } or { "new", "wallpaper" } }
            end
            return true, { page = page, total = 3, total_pages = 2,
                package_ids = page == 1 and { "old" } or { "new", "wallpaper" } }
        end,
    }
    local state = browser.state
    state.readerbackdrop.enabled = true
    state.page = "category_details"
    state.current_category = { id = "screensavers" }
    local function names()
        local out = {}
        for _i, item in ipairs(state.visible_packages) do table.insert(out, item.name) end
        return table.concat(out, ",")
    end

    -- Tags: the most used first, with their counts.
    assert(browser:show_readerbackdrop_groups("tags"))
    assert(state.page == "readerbackdrop_groups" and browser:scroll_key() == "readerbackdrop:tags")
    assert(names() == "All,black and white,quote,Load more tags" and tag_requests[1].sort_by == "popular")
    assert(state.visible_packages[2].count == 40 and state.visible_packages[2].readerbackdrop_group == "tags")
    state.scroll[browser:scroll_key()] = 400
    browser.client.readerbackdrop_tags = function() return false, "offline" end
    assert(not browser:load_more_readerbackdrop() and modal_message == "Could not load tags: offline")
    browser:set_filter("readerbackdrop", "quo")
    assert(state.filters.readerbackdrop == "" and state.readerbackdrop.groups.page == 1)
    browser.client.readerbackdrop_tags = fetch_tags
    assert(browser:load_more_readerbackdrop())
    assert(names() == "All,black and white,quote,zebra" and state.scroll[browser:scroll_key()] == 400)
    assert(not browser:load_more_readerbackdrop() and #tag_requests == 2)
    browser:reload_current_page()
    assert(names() == "All,black and white,quote,zebra" and #tag_requests == 2)

    browser:prompt_sort("readerbackdrop")
    assert(modal_title == "Sort tags" and #modal_rows == 2 and modal_rows[1].text == "Most images"
        and modal_rows[1].checked_func())
    modal_rows[2].callback()
    assert(tag_requests[3].page == 1 and tag_requests[3].sort_by == "name" and state.sorts.readerbackdrop == "name_asc")
    assert(App:new({}).state.sorts.readerbackdrop == "name_asc")
    settings.sorts.readerbackdrop = "name_desc"
    assert(App:new({}).state.sorts.readerbackdrop == "name_asc")
    settings.sorts.readerbackdrop = "stars"
    assert(App:new({}).state.sorts.readerbackdrop == "count")

    browser:prompt_filter("readerbackdrop")
    assert(modal_title == "Search tags")
    browser:set_filter("readerbackdrop", "quo")
    assert(names() == "quote" and tag_requests[4].page == 1 and tag_requests[4].query == "quo")

    browser:set_readerbackdrop_category("quote")
    assert(state.page == "category_details" and names() == "Old")
    assert(image_requests[1].page == 1 and image_requests[1].tag == "quote" and image_requests[1].collection == "")
    browser:set_sort("category", "published_at_desc")
    assert(browser:load_more_readerbackdrop())
    assert(image_requests[3].page == 2 and image_requests[3].tag == "quote" and image_requests[3].sort_by == "createdAt")
    assert(names() == "New,Old" and not browser:load_more_readerbackdrop())
    browser:go_back()
    assert(state.page == "readerbackdrop_groups" and names() == "quote")
    browser:go_back()
    assert(state.page == "category_details" and state.readerbackdrop.tag == "")

    -- Collections: searched by the backend, without a sort of their own.
    local before = #image_requests
    assert(browser:show_readerbackdrop_groups("collections"))
    assert(browser:scroll_key() == "readerbackdrop:collections" and names() == "All,Library")
    assert(state.visible_packages[2].count == 3 and collection_requests[1].page == 1
        and collection_requests[1].sort_by == "likes")
    browser:prompt_sort("readerbackdrop_collections")
    assert(modal_title == "Sort collections" and #modal_rows == 3 and modal_rows[1].text == "Most liked"
        and modal_rows[1].checked_func() and modal_rows[2].text == "Most followed" and modal_rows[3].text == "Newest")
    modal_rows[2].callback()
    assert(collection_requests[2].page == 1 and collection_requests[2].sort_by == "follows"
        and state.page == "readerbackdrop_groups" and names() == "All,Library")
    assert(App:new({}).state.sorts.readerbackdrop_collections == "follows")
    browser:set_filter("readerbackdrop", "lib")
    assert(names() == "Library,Load more collections")
    -- A sort whose first page fails keeps the open list and its sort for Load more.
    state.scroll[browser:scroll_key()] = 300
    browser.client.readerbackdrop_collections = function() return false, "offline" end
    browser:set_sort("readerbackdrop_collections", "newest")
    assert(modal_message == "Could not load collections: offline" and state.sorts.readerbackdrop_collections == "follows")
    assert(names() == "Library,Load more collections" and state.scroll[browser:scroll_key()] == 300)
    browser.client.readerbackdrop_collections = fetch_collections
    assert(browser:load_more_readerbackdrop())
    local more = collection_requests[#collection_requests]
    assert(more.page == 2 and more.query == "lib" and more.sort_by == "follows")
    assert(names() == "Library,Sketches" and state.scroll[browser:scroll_key()] == 300)
    settings.sorts.readerbackdrop_collections = "name_asc"
    assert(App:new({}).state.sorts.readerbackdrop_collections == "likes")
    browser:set_sort("readerbackdrop_collections", "likes")
    browser:prompt_filter("readerbackdrop")
    assert(modal_title == "Search collections")
    browser:set_filter("readerbackdrop", "none")
    assert(names() == "" and collection_requests[#collection_requests].query == "none"
        and collection_requests[#collection_requests].sort_by == "likes")
    browser:set_filter("readerbackdrop", "")
    browser:set_readerbackdrop_collection(state.visible_packages[2])
    assert(state.page == "category_details" and state.readerbackdrop.collection == "library"
        and state.readerbackdrop.collection_name == "Library" and state.readerbackdrop.tag == "")
    local request = image_requests[before + 1]
    assert(request.collection == "library" and request.sort_by == "downloads" and request.tag == "")
    assert(names() == "Old")
    -- The API cannot search or sort a collection's images: the loaded ones are.
    browser:set_filter("category", "New")
    assert(#image_requests == before + 1 and names() == "")
    assert(browser:load_more_readerbackdrop())
    assert(image_requests[before + 2].page == 2 and image_requests[before + 2].collection == "library"
        and image_requests[before + 2].query == "")
    assert(names() == "New")
    browser:set_filter("category", "")
    assert(names() == "New,Old" and not browser:load_more_readerbackdrop())
    browser:go_back()
    assert(state.page == "readerbackdrop_groups" and names() == "All,Library")
    browser:go_back()
    assert(state.page == "category_details" and state.readerbackdrop.collection == ""
        and image_requests[#image_requests].collection == "")

    state.readerbackdrop.collection, state.readerbackdrop.collection_name = "library", "Library"
    browser:show_category_details("wallpapers")
    assert(state.readerbackdrop.collection == "" and state.readerbackdrop.collection_name == nil)
    assert(names() == "Wallpaper" and not browser:load_more_readerbackdrop())

    -- A catalog refresh drops the loaded tags while their page is open.
    state.page = "readerbackdrop_groups"
    state.current_category = { id = "screensavers" }
    state.readerbackdrop = { enabled = true, page = 1, query = "", tag = "", loaded_tag = "", loading = false }
    browser:reload_current_page()
    assert(state.page == "category_details" and state.current_category.id == "screensavers")
    settings.sorts = nil
end)() end

local searched_page, searched_query
local readerbackdrop_search_app = {
    state = {
        filters = { category = "" },
        current_category = { id = "screensavers", label = "Screensavers" },
    },
    reset_scroll = function() end,
    load_readerbackdrop_page = function(_i, page, query)
        searched_page, searched_query = page, query
    end,
    show_category_details = function() end,
}
App.prompt_filter(readerbackdrop_search_app, "category")
assert(modal_title == "Search Screensavers")
App.set_filter(readerbackdrop_search_app, "category", "moon")
assert(searched_page == 1 and searched_query == "moon")

local detection_requests = 0
local detection_app = {
    client = { request = function() detection_requests = detection_requests + 1 end },
}
assert(App.detect_repo_name(detection_app, "https://www.readerbackdrop.com/") == "ReaderBackdrop")
assert(App.detect_repo_name(detection_app, "https://readerbackdrop.com") == "ReaderBackdrop")
assert(detection_requests == 0)

do (function()
    -- While image categories are switched off, tapping one explains and opens nothing.
    local Constants = require("zenpm_constants")
    Constants.IMAGE_CATEGORIES_UNAVAILABLE = true
    local opened, prompted = {}, 0
    local off_app = {
        open_category = App.open_category,
        prompt_image_source = function() prompted = prompted + 1 end,
        has_image_source = function() return false end,
        show_category_details = function(_i, id) table.insert(opened, id) end,
    }
    modal_message = nil
    off_app:open_category("wallpapers")
    assert(modal_message == "Wallpapers are temporarily unavailable.")
    off_app:open_category("screensavers")
    assert(modal_message == "Screensavers are temporarily unavailable.")
    assert(#opened == 0 and prompted == 0)
    off_app:open_category("utility")
    assert(opened[1] == "utility")
    Constants.IMAGE_CATEGORIES_UNAVAILABLE = nil
end)() end

do (function()
    -- ReaderBackdrop is opt-in: an image category without a source offers to add one.
    local repos = { { name = "ZenLabs" } }
    local repo_requests = 0
    local opened, added, on_custom_added, refreshes = {}, {}, nil, 0
    local image_app = {
        state = {
            repos = {},
            packages = {
                { id = "reader", category = "utility", repo = "ZenLabs" },
                { id = "readerbackdrop-kept", category = "wallpapers", repo = "ReaderBackdrop", installed = true },
            },
            readerbackdrop = { enabled = false },
        },
        client = {
            list_repos = function()
                repo_requests = repo_requests + 1
                return true, repos
            end,
            add_repo = function(_i, name, url)
                table.insert(added, { name = name, url = url })
                if added.error then return false, added.error end
                repos = { { name = "ZenLabs" }, { name = "ReaderBackdrop" } }
                return true
            end,
        },
        load_repos = App.load_repos,
        has_readerbackdrop = App.has_readerbackdrop,
        has_image_source = App.has_image_source,
        open_category = App.open_category,
        prompt_image_source = App.prompt_image_source,
        add_readerbackdrop = App.add_readerbackdrop,
        prompt_add_source = function(_i, on_added) on_custom_added = on_added end,
        refresh_repos = function(_i, on_success)
            refreshes = refreshes + 1
            on_success()
        end,
        show_category_details = function(_i, id) table.insert(opened, id) end,
    }
    assert(not image_app:has_readerbackdrop(), "an image left installed must not enable the source")
    assert(repo_requests == 1 and #image_app.state.repos == 1)

    modal_title, modal_rows = nil, nil
    image_app:open_category("utility")
    assert(opened[1] == "utility" and modal_title == nil, "other categories open directly")

    image_app:open_category("wallpapers")
    assert(#opened == 1 and modal_title == "Add a source to browse wallpapers.")
    assert(#modal_rows == 2 and modal_rows[1].text == "Add ReaderBackdrop"
        and modal_rows[2].text == "Add custom repository")
    assert(not modal_options or modal_options.show_cancel ~= false, "the prompt must be dismissible")
    modal_rows[2].callback()
    assert(on_custom_added and #added == 0)
    on_custom_added()
    assert(refreshes == 1 and #opened == 1, "a source without wallpapers leaves the category closed")
    table.insert(image_app.state.packages, { id = "custom-wallpaper", category = "wallpapers", repo = "Custom" })
    on_custom_added()
    assert(refreshes == 2 and opened[2] == "wallpapers", "the category opens once the catalog lists images")
    table.remove(image_app.state.packages)
    table.remove(opened)

    image_app:open_category("screensavers")
    assert(modal_title == "Add a source to browse screensavers.")
    added.error = "offline"
    modal_message = nil
    modal_rows[1].callback()
    assert(modal_message == "Could not add source: offline" and #opened == 1)
    assert(not image_app:has_readerbackdrop())

    added.error = nil
    modal_rows[1].callback()
    assert(added[2].name == "ReaderBackdrop" and added[2].url == "https://www.readerbackdrop.com")
    assert(opened[2] == "screensavers", "the category opens once the source is added")
    assert(image_app:has_readerbackdrop(), "the cached source list must be reloaded after adding")

    modal_title = nil
    image_app:open_category("wallpapers")
    assert(opened[3] == "wallpapers" and modal_title == nil)

    -- A custom repository that ships images is a source for its own category only.
    repos = { { name = "ZenLabs" }, { name = "Custom" } }
    image_app.state.repos = {}
    image_app.state.readerbackdrop = { enabled = false }
    table.insert(image_app.state.packages, { id = "custom-wallpaper", category = "wallpapers", repo = "Custom" })
    image_app:open_category("wallpapers")
    assert(opened[4] == "wallpapers" and modal_title == nil)
    image_app:open_category("screensavers")
    assert(#opened == 4 and modal_title == "Add a source to browse screensavers.")
end)() end

do (function()
    -- Removing a source must drop what was cached from it.
    local Modals = require("ui/modals")
    local confirm = Modals.confirm
    Modals.confirm = function(_i, _j, callback) callback() end
    local shown = 0
    local removal_app = {
        state = {
            repos = { { name = "ZenLabs" }, { name = "ReaderBackdrop" } },
            packages = { { id = "readerbackdrop-loaded", repo = "ReaderBackdrop" } },
            readerbackdrop = { enabled = true, tag = "quote" },
        },
        client = { remove_repo = function() return true end },
        show_sources = function() shown = shown + 1 end,
    }
    App.confirm_remove_source(removal_app, "ReaderBackdrop")
    assert(shown == 1 and #removal_app.state.repos == 0 and #removal_app.state.packages == 0)
    assert(not removal_app.state.readerbackdrop.enabled and removal_app.state.readerbackdrop.tag == "")
    removal_app.state.packages = { { id = "reader" } }
    App.confirm_remove_source(removal_app, "Custom")
    assert(#removal_app.state.packages == 1, "other sources keep the loaded packages")

    local add_app = {
        state = { repos = { { name = "ZenLabs" } } },
        client = { add_repo = function() return true end },
        detect_repo_name = function() return "Custom" end,
        show_sources = function() shown = shown + 1 end,
    }
    App.add_source(add_app, "https://example.com/repo")
    assert(shown == 3 and #add_app.state.repos == 0, "the source list must be reloaded after adding")
    local added_callbacks = 0
    App.add_source(add_app, "https://example.com/repo", function() added_callbacks = added_callbacks + 1 end)
    assert(shown == 3 and added_callbacks == 1, "a caller's follow-up replaces the sources page")
    Modals.confirm = confirm
end)() end

local icon_pack = {
    id = "solar", name = "Solar", category = "iconpacks", platforms = { "koreader" },
    assets = { { asset = "colour.zip" }, { asset = "mono.zip" } },
    installed_assets = { "colour.zip" },
}
do
    (function()
        local Images = require("ui/images")
        local package_icon = Images.package_icon
        Images.package_icon = function() return "/custom/fonts.png", true end
        local file, is_icon = App.package_icon_file({
            image_file_for = function(_i, value) return value end,
        }, { id = "fonts", category = "fonts" })
        assert(file == "/custom/fonts.png" and is_icon)
        Images.package_icon = package_icon
    end)()
end
local colour_entry = App.queue_entry_for({ state = {} }, icon_pack, "uninstall", "colour.zip")
local mono_entry = App.queue_entry_for({ state = {} }, icon_pack, "install", "mono.zip")
assert(colour_entry.key ~= mono_entry.key and mono_entry.is_icon_pack and mono_entry.prompt_restart)
assert(not mono_entry.is_patch and not colour_entry.settings_deleter)
assert(colour_entry.name == "Solar" and mono_entry.name == "Solar")
local icon_tab
App.perform_package_action({
    state = { active_tab = "category" },
    show_package_details = function(_app, id, from_tab, force_reload, tab)
        assert(id == "solar" and from_tab == "category" and not force_reload)
        icon_tab = tab
    end,
}, icon_pack)
assert(icon_tab == "iconpacks")
do
    (function()
        local pack = { id = "solar", category = "iconpacks", assets = { { asset = "colour.zip" } } }
        for _i, advanced in ipairs({ false, true }) do
            local queue_opened, refreshed = false, false
            local app = setmetatable({
                state = { active_tab = "category", advanced = advanced, queue = {} },
                conflicting_packages = function() return {} end,
                show_queue = function() queue_opened = true end,
                refresh = function() refreshed = true end,
                show_package_details = function() error("single icon packs must queue directly") end,
            }, { __index = App })
            app:perform_package_action(pack)
            assert(#app.state.queue == 1)
            local entry = app.state.queue[1]
            assert(entry.action == "install" and entry.asset == "colour.zip")
            assert(entry.key == "solar\0colour.zip" and entry.is_icon_pack and entry.prompt_restart)
            assert(queue_opened == not advanced and refreshed == advanced)
            app:perform_package_action(pack)
            assert(#app.state.queue == 1, "repeated Get must not duplicate the queued pack")
        end
        for _i, pkg in ipairs({
            { id = "solar", category = "iconpacks" },
            { id = "solar", category = "iconpacks", assets = {} },
            { id = "solar", category = "iconpacks", assets = icon_pack.assets },
            { id = "solar", category = "iconpacks", assets = pack.assets,
                installed = true, installed_assets = { "colour.zip" } },
        }) do
            local selected_tab
            App.perform_package_action({
                state = { active_tab = "category" },
                queue_package_action = function() error("this pack must keep the selection screen") end,
                show_package_details = function(_j, _k, _l, _m, tab) selected_tab = tab end,
            }, pkg)
            assert(selected_tab == "iconpacks")
        end
    end)()
end
do
    (function()
        local actions = {}
        local pack = require("models").installed_icon_pack_item(icon_pack, "colour.zip")
        pack.update_available = true
        local entry = App.queue_entry_for({ state = {} }, pack, "update", "colour.zip")
        assert(entry.name == "Solar" and entry.key == colour_entry.key and entry.asset == "colour.zip")
        local solar_app = {
            state = {},
            package_action_failure_stats = function() return 0 end,
            client = { package_action = function(_i, id, action, asset)
                assert(id == "solar" and action == "install" and asset == "colour.zip")
                return true
            end },
            poll_package_action = function(_i, op) assert(op.name == "Solar") end,
        }
        App.run_package_action(solar_app, pack, "install", "colour.zip")
        -- Progress shows in the banner, not a dialog.
        assert(App.package_progress_view(solar_app).title == "Installing Solar")
        App.perform_package_action({
            state = {},
            package_icon_file = function() return nil end,
            queue_package_action = function(_i, pkg, action, asset)
                assert(pkg == pack and asset == "colour.zip")
                table.insert(actions, action)
            end,
        }, pack)
        assert(package_modify_callbacks.update and package_modify_callbacks.reinstall)
        package_modify_callbacks.update()
        package_modify_callbacks.reinstall()
        assert(actions[1] == "update" and actions[2] == "reinstall")
    end)()
end
assert(App.package_action_succeeded({}, {
    is_icon_pack = true, action = "install", asset = "colour.zip",
}, icon_pack))
assert(not App.package_action_succeeded({}, {
    is_icon_pack = true, action = "install", asset = "mono.zip",
}, icon_pack))

do
    (function()
        local loader = require("pluginloader")
        local previous_plugins, previous_packs = loader.loaded_plugins, package.loaded["common/icon_packs"]
        local packs = {
            { id = "previous", name = "Previously Installed" },
            { id = "zen-solar-colour", name = "Solar Colour" },
            { id = "zen-solar-mono", name = "Solar Mono" },
        }
        icon_pack.installed_icon_pack_ids = {
            ["colour.zip"] = "zen-solar-colour", ["mono.zip"] = "zen-solar-mono",
        }
        package.loaded["common/icon_packs"] = { scan = function() return { packs = packs } end }
        local saved, saves = nil, 0
        local zen = {
            path = "/tmp/zenos.koplugin",
            config = { features = { custom_icons_enabled = false, keep = true },
                custom_icons = { active_pack = "previous", keep = true } },
            saveConfig = function(self)
                saves = saves + 1
                saved = { enabled = self.config.features.custom_icons_enabled, id = self.config.custom_icons.active_pack }
            end,
        }
        loader.loaded_plugins = { zen }
        local app = setmetatable({
            state = { packages = { { id = "zen-ui", plugin_module = "zenos", installed = true }, icon_pack } },
            package_disabled = function() return false end,
            refresh_queue_package_state = function() end,
            refresh = function() end,
            close_queue = function() end,
            reload_current_page = function() end,
        }, { __index = App })
        local operations = {
            { id = "solar", action = "install", asset = "colour.zip", pkg = icon_pack, prompt_restart = true },
            { id = "solar", action = "install", asset = "mono.zip", pkg = icon_pack, prompt_restart = true },
        }
        local batch = { operations = operations, index = 1, succeeded = {}, failed = {}, settings_cleanup = {} }
        local finished
        app.run_package_action = function(_app, _pkg, _action, _asset, _done, options) options.on_result(true) end
        app.remove_queue_entry = function() end
        app.finish_queue_batch = function() finished = true end
        App.run_next_queue_operation(app, batch)
        assert(finished and batch.icon_pack_installed and #batch.succeeded == 2)
        app.finish_queue_batch = nil
        restart_message = nil
        App.finish_queue_batch(app, batch)
        assert(modal_title == "Do you want to use Solar Colour now?" and #modal_rows == 1)
        assert(modal_rows[1].text == "Use icon pack")
        assert(restart_message == nil and saves == 0)
        modal_options.cancel_callback()
        assert(modal_title == "Do you want to use Solar Mono now?" and #modal_rows == 1)
        assert(restart_message == nil and saves == 0 and zen.config.custom_icons.active_pack == "previous")
        modal_rows[1].callback()
        assert(saved.enabled and saved.id == "zen-solar-mono")
        assert(zen.config.features.keep and zen.config.custom_icons.keep)
        assert(restart_message:find("Restart KOReader to apply the changes.", 1, true))

        local continued = 0
        local continue = function() continued = continued + 1 end
        local colour_install = { operations[1] }
        assert(app:prompt_installed_icon_packs(colour_install, continue))
        assert(modal_title == "Do you want to use Solar Colour now?" and modal_rows[1].text == "Use icon pack")
        modal_options.cancel_callback()
        assert(continued == 1 and saves == 1 and saved.id == "zen-solar-mono")
        assert(app:prompt_installed_icon_packs(colour_install, continue))
        modal_rows[1].callback()
        assert(continued == 2 and saved.enabled and saved.id == "zen-solar-colour")

        packs = { packs[2] }
        assert(app:prompt_installed_icon_packs(colour_install, continue))
        assert(modal_title == "Do you want to use Solar Colour now?" and #modal_rows == 1)
        modal_options.cancel_callback()
        assert(continued == 3 and saves == 2)

        zen.config.features.custom_icons_enabled = false
        zen.saveConfig = function() error("settings write failed") end
        packs = { { id = "zen-solar-mono", name = "Different" } }
        assert(app:prompt_installed_icon_packs({ operations[2] }, continue))
        modal_rows[1].callback()
        assert(modal_title:find("Could not activate icon pack: ", 1, true))
        assert(zen.config.custom_icons.active_pack == "zen-solar-colour" and saves == 2)
        assert(zen.config.features.custom_icons_enabled == false)
        assert(continued == 3)
        modal_rows[1].callback()
        assert(continued == 4)

        -- Single operations use the same confirmation-before-restart flow.
        app.load_packages = function() return true, app.state.packages end
        app.package_action_succeeded = function() return true end
        app.package_action_failure_detail = function() return nil end
        app.client = {}
        for _i, action in ipairs({ "install", "update", "reinstall" }) do
            restart_message = nil
            App.poll_package_action(app, {
                id = "solar", name = "Solar", action = action, asset = "mono.zip",
                is_icon_pack = true, prompt_restart = true,
            }, 1)
            assert(modal_title == "Do you want to use Different now?" and restart_message == nil)
            modal_options.cancel_callback()
            assert(restart_message:find("Restart KOReader to apply the change.", 1, true))
        end

        for _i, action in ipairs({ "install", "uninstall" }) do
            batch = { operations = { { id = "solar", action = action, pkg = icon_pack } },
                index = 1, succeeded = {}, failed = {}, settings_cleanup = {} }
            app.run_package_action = function(_app, _pkg, _action, _asset, _done, options)
                options.on_result(action == "uninstall", action == "install" and "download failed" or nil)
            end
            app.finish_queue_batch = function() end
            App.run_next_queue_operation(app, batch)
            assert(not batch.icon_pack_installed, "failed installs and removals must not offer activation")
            modal_title = nil
            App.finish_queue_batch(app, batch)
            assert(modal_title == nil, "failed installs and removals must not offer activation")
        end
        app.package_disabled = function() return true end
        assert(not app:prompt_installed_icon_packs(colour_install, continue))
        app.package_disabled = function() return false end
        loader.loaded_plugins = {}
        assert(not app:prompt_installed_icon_packs(colour_install, continue))
        loader.loaded_plugins = { zen }
        assert(not app:prompt_installed_icon_packs(colour_install, continue), "unrelated packs must not be offered")
        assert(not app:prompt_installed_icon_packs({ { id = "solar", action = "install", asset = "missing.zip" } }, continue))
        packs = {}
        assert(not app:prompt_installed_icon_packs(colour_install, continue))
        package.loaded["common/icon_packs"] = nil
        assert(not app:prompt_installed_icon_packs(colour_install, continue))
        loader.loaded_plugins, package.loaded["common/icon_packs"] = previous_plugins, previous_packs
    end)()
end

-- Cancelling queued actions: the current one (the queue goes on) or the
-- rest of the queue. Cancelled and unrun actions stay queued.
do
    (function()
        local ModalsModule = require("ui/modals")
        local original_status = ModalsModule.status
        local shown
        ModalsModule.status = function(text, buttons) shown = { text = text, buttons = buttons } end

        -- The backend's definitive cancelled status ends the poll at once.
        local result
        local polled = {
            busy = true,
            client = { package_operation = function() return true, { status = "cancelled" } end },
            load_packages = function() error("package list should not load") end,
            package_action_failure_detail = function() error("log polling should not run") end,
        }
        App.poll_package_action(polled, {
            id = "reader", name = "Reader", action = "install", operation_id = "op-7",
            on_result = function(ok, detail, op) result = { ok, detail, op } end,
        }, 1)
        assert(result[1] == false and result[2] == "Cancelled." and result[3].cancelled)
        assert(not polled.busy)

        -- The banner's X asks which to cancel while more follow.
        local cancel_requests = {}
        local cancel_reply = { status = "running", cancel_requested = true }
        local app = setmetatable({
            state = { queue = { {} } },
            client = {
                cancel_package_operation = function(_i, id)
                    table.insert(cancel_requests, id)
                    return true, cancel_reply
                end,
            },
        }, { __index = App })
        local batch = { operations = { {}, {}, {} }, index = 1 }
        local op = { name = "Reader", action = "install", operation_id = "op-8" }
        app.active_batch = batch
        App.set_package_progress(app, op, batch)
        assert(App.package_progress_view(app).title == "Queue 1/3: Installing Reader")
        local buttons = App.queue_cancel_buttons(app, op, batch)
        assert(#buttons == 2 and buttons[1].text == "Cancel this" and buttons[2].text == "Cancel all")
        assert(App.package_progress_view(app).cancellable)
        modal_rows = nil
        App.cancel_package_progress(app)
        assert(#modal_rows == 2 and modal_rows[1].text == "Cancel this" and modal_rows[2].text == "Cancel all")
        assert(modal_title == "Queue 1/3: Installing Reader")
        assert(#cancel_requests == 0, "the X only asks while more are queued")
        -- The rest of the banner opens the queue.
        local queue_shown = false
        app.queue_count = function() return 1 end
        app.show_queue = function() queue_shown = true end
        App.show_package_progress_queue(app)
        assert(queue_shown)
        buttons[1].callback()
        assert(#cancel_requests == 1 and cancel_requests[1] == "op-8")
        assert(op.cancel_requested and not batch.stop_requested)
        assert(App.package_progress_view(app).detail == "Cancelling...")
        assert(shown == nil, "cancelling shows no dialog: the banner says it")
        buttons = App.queue_cancel_buttons(app, op, batch)
        assert(#buttons == 1 and buttons[1].text == "Cancel all")
        buttons[1].callback()
        assert(#cancel_requests == 1, "a cancelled action is not cancelled twice")
        assert(batch.stop_requested and App.queue_cancel_buttons(app, op, batch) == nil)
        assert(App.package_progress_view(app).detail == "Cancelling the queue...")
        assert(not App.package_progress_view(app).cancellable, "nothing left to cancel: no X")

        -- The last action offers a single cancel; a step that is changing
        -- files finishes first.
        batch = { operations = { {}, {} }, index = 2 }
        op = { name = "Reader", action = "install", operation_id = "op-9" }
        app.active_batch = batch
        App.set_package_progress(app, op, batch)
        buttons = App.queue_cancel_buttons(app, op, batch)
        assert(#buttons == 1 and buttons[1].text == "Cancel")
        cancel_reply = { status = "running", cancel_requested = true, applying = true }
        -- The X cancels the last action at once, without asking.
        modal_rows = nil
        App.cancel_package_progress(app)
        assert(modal_rows == nil and #cancel_requests == 2 and cancel_requests[2] == "op-9")
        assert(App.package_progress_view(app).detail == "Finishing before it stops...")
        -- The plugin swap cannot be cancelled.
        op = { name = "ZenPM", action = "update", operation_id = "op-z" }
        app.active_batch = batch
        App.set_package_progress(app, op, batch)
        app.state.package_progress.no_cancel = true
        assert(not App.package_progress_view(app).cancellable)
        App.cancel_package_progress(app)
        assert(#cancel_requests == 2)
        -- Without an operation id (an older backend) nothing is sent.
        batch = { operations = { {}, {} }, index = 1 }
        op = { name = "Reader", action = "install" }
        app.active_batch = batch
        App.set_package_progress(app, op, batch)
        App.cancel_queue_operation(app, op, batch, true)
        assert(#cancel_requests == 2 and batch.stop_requested)
        assert(App.package_progress_view(app).detail == "Finishing this, then stopping the queue...")
        assert(App.queue_cancel_buttons(app, {}, nil) == nil)

        -- A stale choice can only stop the whole queue, using the live ID.
        batch = { operations = { {}, {}, {} }, index = 1 }
        app.active_batch = batch
        op = { name = "Old", action = "install", operation_id = "op-old" }
        app:set_package_progress(op, batch)
        buttons = app:queue_cancel_buttons(op, batch)
        batch.index = 2
        local current = { name = "Next", action = "install", operation_id = "op-next" }
        app:set_package_progress(current, batch)
        buttons[1].callback()
        assert(not op.cancel_requested and not current.cancel_requested and #cancel_requests == 2)
        buttons[2].callback()
        assert(current.cancel_requested and batch.stop_requested and cancel_requests[3] == "op-next")
        local previous = batch
        batch = { operations = { {}, {} }, index = 1 }
        app.active_batch = batch
        previous.stop_requested = false
        buttons[2].callback()
        assert(not previous.stop_requested and not batch.stop_requested and #cancel_requests == 3)

        local attempts = 0
        app.client.cancel_package_operation = function()
            attempts = attempts + 1
            if attempts == 1 then return false, "timeout" end
            return false, "unsupported", 404
        end
        op = { name = "Reader", action = "install", operation_id = "op-retry" }
        app:set_package_progress(op, batch)
        app:queue_cancel_buttons(op, batch)[2].callback()
        assert(not op.cancel_requested and modal_message:find("timeout", 1, true))
        assert(batch.stop_requested and app:package_progress_view().cancellable)
        app:cancel_package_progress()
        assert(attempts == 2 and op.cancel_requested and not app:package_progress_view().cancellable)

        -- Queued actions run with the batch: their progress shows in the
        -- banner, which can cancel them.
        local action_opts
        local banner_app = {
            state = {},
            package_action_failure_stats = function() return 0 end,
            client = { package_action = function() return true, { operation_id = "op-10" } end },
            poll_package_action = function(_i, poll_op) action_opts = poll_op end,
        }
        App.run_package_action(banner_app, { id = "reader", name = "Reader" }, "install", nil, nil, {
            batch = { operations = { {}, {} }, index = 1 },
        })
        assert(action_opts.operation_id == "op-10")
        assert(banner_app.state.package_progress.op == action_opts)
        assert(App.package_progress_view(banner_app).title == "Queue 1/2: Installing Reader")

        -- Cancelling one action lets the queue go on.
        local removed = {}
        local finished
        local function queue_app(outcomes)
            return setmetatable({
                state = {},
                remove_queue_entry = function(_i, entry) table.insert(removed, entry.name) end,
                finish_queue_batch = function(_i, b) finished = b end,
                run_package_action = function(_i, _pkg, _action, _asset, _done, options)
                    assert(options.batch)
                    local outcome = table.remove(outcomes, 1)
                    if outcome == "stop" then options.batch.stop_requested = true end
                    if outcome == "ok" then
                        options.on_result(true)
                    else
                        options.on_result(false, "Cancelled.", { cancelled = true })
                    end
                end,
            }, { __index = App })
        end
        local function new_batch()
            return {
                operations = {
                    { name = "A", action = "install", pkg = {} },
                    { name = "B", action = "install", pkg = {} },
                    { name = "C", action = "install", pkg = {} },
                },
                index = 1, succeeded = {}, failed = {}, cancelled = {}, settings_cleanup = {},
            }
        end
        App.run_next_queue_operation(queue_app({ "cancel", "ok", "ok" }), new_batch())
        assert(#finished.succeeded == 2 and #finished.cancelled == 1 and #finished.failed == 0)
        assert(#removed == 2 and removed[1] == "B" and removed[2] == "C")
        assert(App.queue_result_text({}, finished)
            == "Queue completed: 2 succeeded, 0 failed, 1 cancelled.\n\nCancelled actions are still in the queue.")

        -- Cancelling the queue runs nothing further.
        removed = {}
        App.run_next_queue_operation(queue_app({ "ok", "stop" }), new_batch())
        assert(#removed == 1 and removed[1] == "A" and finished.index == 3)
        assert(App.queue_cancelled_count(finished) == 2)
        assert(App.queue_result_text({}, finished)
            == "Queue cancelled: 1 succeeded, 0 failed, 2 cancelled.\n\nCancelled actions are still in the queue.")

        -- A cancelled queue stays open with what is left, without an error.
        local closed = false
        local finish_app = setmetatable({
            state = {},
            refresh_queue_package_state = function() end,
            refresh = function() end,
            close_queue = function() closed = true end,
            reload_current_page = function() end,
        }, { __index = App })
        modal_message = nil
        App.finish_queue_batch(finish_app, finished)
        assert(not closed and not finish_app.state.queue_running)
        assert(modal_message:find("Queue cancelled: 1 succeeded", 1, true))

        -- A cancel that came too late to stop the last action is a success.
        local late = new_batch()
        late.operations = { late.operations[1] }
        late.index, late.stop_requested, late.succeeded = 2, true, { late.operations[1] }
        assert(App.queue_cancelled_count(late) == 0)
        assert(App.queue_result_text({}, late) == "Queue completed: 1 succeeded.")
        finish_app.state.page = "queue"
        App.finish_queue_batch(finish_app, late)
        assert(closed)

        ModalsModule.status = original_status
    end)()
end

-- An operation id means a cheap status endpoint: poll soon, then every
-- second, and pass its progress to the banner. Without one keep the old pace.
do
    (function()
        local Constants = require("zenpm_constants")
        local UIManager = require("ui/uimanager")
        local original_schedule = UIManager.scheduleIn
        Constants.PACKAGE_OPERATION_FIRST_POLL_SECONDS = 0.3
        Constants.PACKAGE_OPERATION_POLL_SECONDS = 1
        local delays, pending = {}, nil
        UIManager.scheduleIn = function(_i, delay, callback)
            table.insert(delays, delay)
            pending = callback
        end
        local statuses = {
            { status = "running", stage = "downloading", bytes_done = 1048576, bytes_total = 4194304 },
            { status = "running", stage = "installing" },
        }
        local op = { id = "reader", name = "Reader", action = "install", operation_id = "op-1" }
        local app = setmetatable({
            busy = true,
            state = {},
            client = { package_operation = function() return true, table.remove(statuses, 1) end },
        }, { __index = App })
        App.set_package_progress(app, op, nil)
        App.poll_package_action(app, op, 1)
        assert(delays[1] == 0.3)
        pending()
        assert(delays[2] == 1, "later polls come every second")
        local shown = App.package_progress_view(app)
        assert(shown.title == "Installing Reader")
        assert(shown.detail == "Downloading · 1.0 MB of 4.0 MB" and shown.percent == 25 and shown.fill == 0.25)
        pending()
        shown = App.package_progress_view(app)
        assert(shown.detail == "Installing..." and shown.percent == nil and shown.fill == 1)

        delays = {}
        App.poll_package_action(app, { id = "reader", action = "install" }, 1)
        assert(delays[1] == Constants.POLL_DELAY_SECONDS)
        UIManager.scheduleIn = original_schedule
        Constants.PACKAGE_OPERATION_FIRST_POLL_SECONDS = nil
        Constants.PACKAGE_OPERATION_POLL_SECONDS = nil
    end)()
end

-- What the banner says, and when it is redrawn.
do
    (function()
        local repaints = 0
        local app = setmetatable({
            state = {},
            view = { repaint_progress_banner = function() repaints = repaints + 1 end },
        }, { __index = App })
        local op = { name = "Reader", action = "update" }
        App.set_package_progress(app, op, nil)
        assert(App.package_progress_view(app).detail == "Please wait...")
        App.update_package_progress(app, op, { stage = "downloading", bytes_done = 300 * 1024, bytes_total = 0 })
        local shown = App.package_progress_view(app)
        assert(shown.title == "Updating Reader" and shown.detail == "Downloading · 300 KB" and shown.percent == nil)
        local before = repaints
        App.update_package_progress(app, op, { stage = "downloading", bytes_done = 310 * 1024, bytes_total = 0 })
        assert(repaints == before, "a small step does not redraw the e-ink screen")
        App.update_package_progress(app, op, { stage = "downloading", bytes_done = 600 * 1024, bytes_total = 0 })
        assert(repaints == before + 1)
        App.update_package_progress(app, op, {
            stage = "downloading", current_package = "libfoo", bytes_done = 1, bytes_total = 2,
        })
        assert(App.package_progress_view(app).detail == "libfoo · Downloading · 1 KB of 1 KB")
        -- Progress for an action no longer shown is ignored.
        App.update_package_progress(app, { name = "Other" }, { stage = "installing" })
        assert(App.package_progress_view(app).detail:find("libfoo", 1, true))
        App.clear_package_progress(app)
        assert(App.package_progress_view(app) == nil)
    end)()
end

-- An action started while the queue runs joins it: no "operation in
-- progress", no queue page, and it runs before a ZenPM self-update.
do
    (function()
        local refreshes = 0
        local app = setmetatable({
            state = { queue = {}, advanced = false, page = "installed" },
            client = { get_package_assets = function() return true, { auto = "auto.zip" } end },
            refresh = function() refreshes = refreshes + 1 end,
            show_queue = function() error("the queue page must not open while the queue runs") end,
            conflicting_packages = function() return {} end,
        }, { __index = App })
        local running = { key = "a\0", name = "A", action = "install", pkg = {} }
        local zenpm = { key = "zenpm\0", name = "ZenPM", action = "update", self_update = true }
        local batch = { operations = { running, zenpm }, index = 1 }
        app.state.queue = { running, zenpm }
        app.state.queue_running = true
        app.active_batch = batch
        modal_message = nil
        assert(app:queue_package_action({ id = "b", name = "B", platforms = { "koreader" } }, "install"))
        assert(#batch.operations == 3 and batch.operations[2].id == "b" and batch.operations[3] == zenpm)
        assert(batch.operations[2].asset == "auto.zip", "a joining install gets its build")
        assert(#app.state.queue == 3 and modal_message == "Added to Queue")
        -- The same action again replaces the waiting one.
        assert(app:queue_package_action({ id = "b", name = "B", platforms = { "koreader" } }, "uninstall"))
        assert(#batch.operations == 3 and batch.operations[2].action == "uninstall" and #app.state.queue == 3)
        -- Build selection leaves the old action in both lists until it succeeds.
        local old = batch.operations[2]
        local function replace()
            app:queue_package_action({ id = "b", name = "B" }, "install")
            assert(app.state.queue[3] == old and batch.operations[2] == old)
        end
        app.client.get_package_assets = function() return false, "offline" end
        replace()
        app.client.get_package_assets = function()
            return true, { needs_choice = true, candidates = { { asset = "build.zip" } } }
        end
        replace()
        modal_options.cancel_callback()
        assert(app.state.queue[3] == old and batch.operations[2] == old)
        replace()
        batch.index = 2
        modal_rows[1].callback()
        assert(app.state.queue[3] == old and batch.operations[2] == old)
        batch.index = 1
        replace()
        modal_rows[1].callback()
        assert(app.state.queue[3] == batch.operations[2] and batch.operations[2].asset == "build.zip")
        -- The action in progress cannot be queued again.
        assert(not app:queue_package_action({ id = "a", name = "A" }, "install"))
        assert(modal_message == "A is already in progress.")

        -- Once the queue is finishing, a new action waits for a new pass.
        batch.finishing = true
        assert(app:queue_package_action({ id = "c", name = "C", platforms = { "koreader" } }, "uninstall", nil,
            { silent = true }))
        assert(#batch.operations == 3 and app.queue_rerun)
        local c_entry = app.state.queue[#app.state.queue]
        assert(c_entry.id == "c" and c_entry.auto_queued)
        local rerun_only
        app.confirm_queue = function(_i, only) rerun_only = only end
        app.refresh_queue_package_state = function() end
        app.reload_current_page = function() end
        local queued_ticks_before = queued_ticks
        queued_ticks = {}
        batch.succeeded, batch.failed, batch.settings_cleanup = { running }, {}, {}
        App.finish_queue_batch(app, batch)
        assert(not app.state.queue_running and app.active_batch == nil and not app.queue_rerun)
        assert(app.state.page == "installed", "finishing does not leave the page the reader is on")
        for _i, tick in ipairs(queued_ticks) do tick() end
        queued_ticks = queued_ticks_before
        assert(rerun_only and rerun_only(c_entry) and not rerun_only(zenpm),
            "the new pass runs only what came in late")
    end)()
end

-- Confirming the queue returns to the page it was opened from: the queue
-- runs in the background.
do
    (function()
        local app = setmetatable({
            state = {
                page = "queue", queue_origin = { page = "search", active_tab = "search" },
                queue = { { key = "u", id = "u", name = "U", action = "uninstall", pkg = {} } },
            },
            refresh = function() end,
            reset_scroll = function() end,
            run_next_queue_operation = function() end,
        }, { __index = App })
        App.confirm_queue(app)
        assert(app.state.queue_running and app.state.page == "search" and app.active_batch)
        assert(app.active_batch.operations[1].id == "u")
    end)()
end

-- Closing ZenPM on Android while the queue runs keeps the backend up until
-- the queue is done.
do
    (function()
        local stops = 0
        local app = setmetatable({
            state = { queue_running = true },
            daemon = {
                is_android = function() return true end,
                stop_standalone_backend = function() stops = stops + 1 end,
            },
            backend_ready = true,
            restore_koreader_exit = function() end,
        }, { __index = App })
        local menu = { exitOrRestart = function() end }
        local original_exit = menu.exitOrRestart
        app.plugin = { ui = { menu = menu } }
        app:intercept_koreader_exit()
        assert(App.close(app))
        assert(menu.exitOrRestart ~= original_exit)
        assert(stops == 0 and app.backend_ready and app.stop_backend_when_idle)
        app.release_when_idle = function() error("reopened app was released") end
        app.view = {}
        app.navigate = function() end
        app.refresh_catalog_on_open = function() end
        app.schedule_plugin_scan_after_open = function() end
        app.backend_health_check_scheduled = true
        app:show()
        assert(not app.release_when_idle and not app.stop_backend_when_idle)
        app.view = nil
        assert(app:close())
        App.stop_backend_if_idle(app)
        assert(stops == 0, "not while the queue runs")
        app.state.queue_running = false
        App.stop_backend_if_idle(app)
        assert(stops == 1 and not app.backend_ready and not app.stop_backend_when_idle)
        assert(menu.exitOrRestart == original_exit)
    end)()
end

-- With ZenPM closed while the queue runs, a plugin update waits for the
-- reader to close their book instead of closing it under them.
do
    (function()
        local ReaderUI = require("apps/reader/readerui")
        local UIManager = require("ui/uimanager")
        local original_schedule = UIManager.scheduleIn
        local original_instance = ReaderUI.instance
        local waiting
        UIManager.scheduleIn = function(_i, _delay, callback) waiting = callback end
        ReaderUI.instance = { document = { file = "/books/open.epub" } }
        local started = 0
        local app = setmetatable({
            state = {},
            package_action_failure_stats = function() return 0 end,
            client = { package_action = function() started = started + 1 return true, { operation_id = "op-w" } end },
            poll_package_action = function() end,
        }, { __index = App })
        local pkg = { id = "reader-plugin", name = "Reader", installed = true, platforms = { "koreader" } }
        App.run_package_action(app, pkg, "update", nil, nil, { batch = { operations = { {} }, index = 1 } })
        assert(started == 0 and waiting, "the book stays open while ZenPM is closed")
        assert(App.package_progress_view(app).detail == "Waiting for the book to close...")
        ReaderUI.instance = nil
        local retry = waiting
        waiting = nil
        retry()
        assert(started == 1 and waiting == nil, "the update goes ahead once the book is closed")

        local batch = { operations = { { name = "ZenPM", self_update = true } }, index = 1 }
        app.active_batch = batch
        app.apply_update = function() started = started + 1 end
        ReaderUI.instance = {}
        app:run_next_queue_operation(batch)
        assert(waiting and started == 1 and app.state.package_progress.op.waiting_for_book)
        ReaderUI.instance = nil
        waiting()
        assert(started == 2)
        ReaderUI.instance, app.view = {}, {}
        app:run_next_queue_operation(batch)
        assert(started == 3, "a visible update can close the book immediately")
        UIManager.scheduleIn = original_schedule
        ReaderUI.instance = original_instance
    end)()
end

-- Stopping the queue while a plugin update waits for the book cancels it
-- without starting it.
do
    (function()
        local ReaderUI = require("apps/reader/readerui")
        local UIManager = require("ui/uimanager")
        local original_schedule = UIManager.scheduleIn
        local original_instance = ReaderUI.instance
        local waiting
        UIManager.scheduleIn = function(_i, _delay, callback) waiting = callback end
        ReaderUI.instance = { document = { file = "/books/open.epub" } }
        local started, result = 0, nil
        local app = setmetatable({
            state = {},
            package_action_failure_stats = function() return 0 end,
            client = { package_action = function() started = started + 1 return true, {} end },
            poll_package_action = function() end,
        }, { __index = App })
        local batch = { operations = { {} }, index = 1 }
        local pkg = { id = "reader-plugin", name = "Reader", installed = true, platforms = { "koreader" } }
        App.run_package_action(app, pkg, "update", nil, nil, {
            batch = batch,
            on_result = function(ok, detail, op) result = { ok, detail, op } end,
        })
        assert(waiting and app.busy)
        batch.stop_requested = true
        local retry = waiting
        waiting = nil
        retry()
        assert(started == 0 and waiting == nil and not app.busy)
        assert(result and result[1] == false and result[2] == "Cancelled." and result[3].cancelled)
        UIManager.scheduleIn = original_schedule
        ReaderUI.instance = original_instance
    end)()
end

-- An action whose asset was picked after the queue finished starts a new
-- pass itself: the finished queue would never pick it up.
do
    (function()
        local rerun_only
        local app = setmetatable({
            state = { queue = {}, advanced = false, page = "installed", queue_running = true },
            client = { get_package_assets = function() return true, { auto = "auto.zip" } end },
            refresh = function() end,
            conflicting_packages = function() return {} end,
            confirm_queue = function(_i, only) rerun_only = only end,
        }, { __index = App })
        app.active_batch = nil
        app.state.queue_running = false
        assert(App.add_to_running_queue(app, { key = "d\0", id = "d", name = "D", action = "install",
            pkg = { id = "d", name = "D", platforms = { "koreader" } } }, { silent = true }))
        local entry = app.state.queue[1]
        assert(entry.auto_queued and not app.queue_rerun)
        assert(rerun_only and rerun_only(entry))
    end)()
end

-- When the queue ends, the page the reader moved to is reloaded; the queue
-- page is left and the page behind it reloaded once.
do
    (function()
        local reloads, left = 0, 0
        local function finished_app(page)
            local app = setmetatable({
                state = { queue = {}, page = page, queue_running = true },
                view = {},
                refresh = function() end,
                refresh_queue_package_state = function() end,
                reload_current_page = function() reloads = reloads + 1 end,
                close_queue = function(self) left = left + 1 self.state.page = "installed" end,
            }, { __index = App })
            local batch = { operations = {}, index = 1, succeeded = {}, failed = {}, settings_cleanup = {} }
            app.active_batch = batch
            return app, batch
        end
        local app, batch = finished_app("category")
        App.finish_queue_batch(app, batch)
        assert(reloads == 1 and left == 0 and app.state.page == "category")
        reloads = 0
        app, batch = finished_app("queue")
        App.finish_queue_batch(app, batch)
        assert(reloads == 1 and left == 1)
    end)()
end

-- Restarting while the queue runs waits for the queue to finish.
do
    (function()
        local UIManager = require("ui/uimanager")
        local original_next_tick = UIManager.nextTick
        UIManager.nextTick = function() end
        local app = setmetatable({
            state = { queue = {}, page = "installed", queue_running = true },
            view = {},
            refresh = function() end,
            refresh_queue_package_state = function() end,
            reload_current_page = function() end,
        }, { __index = App })
        status_message = nil
        App.restart_koreader(app, true)
        assert(status_message == nil and app.restart_after_queue and app.restart_after_queue.reopen)
        assert(modal_message == "KOReader will restart when the queue finishes.")
        local batch = { operations = {}, index = 1, succeeded = {}, failed = {}, settings_cleanup = {} }
        app.active_batch = batch
        App.finish_queue_batch(app, batch)
        assert(status_message == "Restarting..." and app.restart_after_queue == nil)

        -- When something failed, the summary comes first, in a restart prompt.
        status_message, restart_message = nil, nil
        app.state.queue_running = true
        App.restart_koreader(app, false)
        local failed = { key = "f", name = "F", action = "install" }
        batch = { operations = { failed }, index = 1, succeeded = {}, failed = { failed }, settings_cleanup = {} }
        app.active_batch = batch
        App.finish_queue_batch(app, batch)
        assert(status_message == nil and restart_message and app.restart_after_queue == nil)

        -- A queue given up before anything ran still restarts.
        app.state.queue_running = true
        App.restart_koreader(app, false)
        app.client = { get_package_assets = function() return false, "offline" end }
        App.prepare_queue_assets(app, { { key = "g\0", id = "g", name = "G", action = "install",
            pkg = { id = "g", name = "G", platforms = { "koreader" } } } }, 1, function()
            error("assets could not load")
        end)
        assert(not app.state.queue_running and status_message == "Restarting...")
        UIManager.nextTick = original_next_tick
    end)()
end

-- Exiting KOReader while the queue runs asks first: the backend stops on exit.
do
    (function()
        local exits, closes, confirmed = {}, 0, nil
        local menu = {}
        function menu:exitOrRestart(...) table.insert(exits, { self, ... }) end
        local app = setmetatable({
            state = { queue_running = true },
            plugin = { ui = { menu = menu } },
            close = function() closes = closes + 1 end,
        }, { __index = App })
        local Modals = require("ui/modals")
        local original_confirm = Modals.confirm
        Modals.confirm = function(text, ok_text, callback) confirmed = { text, ok_text, callback } end
        App.intercept_koreader_exit(app)
        menu:exitOrRestart("restart", nil)
        assert(#exits == 0 and closes == 0 and confirmed and confirmed[2] == "Exit")
        confirmed[3]()
        assert(closes == 1 and #exits == 1 and exits[1][1] == menu and exits[1][2] == "restart")
        assert(not app.exit_hook)
        App.intercept_koreader_exit(app)
        app.state.queue_running = false
        confirmed = nil
        menu:exitOrRestart()
        assert(confirmed == nil and closes == 2 and #exits == 2)
        Modals.confirm = original_confirm
        App.restore_koreader_exit(app)
    end)()
end

-- Settings that run their own task say why they did nothing while busy.
do
    (function()
        local app = setmetatable({ state = {}, busy = true }, { __index = App })
        modal_message = nil
        App.start_update(app)
        assert(modal_message == "Wait for the current action to finish.")
    end)()
end

-- A deferred font removal hands off to the next session. The rest of
-- this batch can run and release the pending restart.
do
    (function()
        zenos.config.library_font.font_face = "/tmp/fonts/example/Custom.ttf"
        local font = { id = "font-example", category = "fonts" }
        local first = { id = font.id, pkg = font, action = "uninstall" }
        local second = { name = "ZenPM", self_update = true }
        local batch = { operations = { first, second }, index = 1, succeeded = {}, failed = {}, settings_cleanup = {} }
        local app = setmetatable({
            state = { queue_running = true, queue = { first, second } },
            active_batch = batch,
            refresh_queue_package_state = function() end,
            apply_update = function(self, complete)
                assert(self.restart_after_queue and self.state.queue[1] == second)
                complete(true)
            end,
        }, { __index = App })
        status_message = nil
        app:run_next_queue_operation(batch)
        assert(settings.pending_font_uninstalls[1].id == font.id)
        assert(not app.state.queue_running and not app.active_batch and #app.state.queue == 0)
        assert(status_message == "Restarting..." and not app.restart_after_queue)
    end)()
end

print("app tests passed")
