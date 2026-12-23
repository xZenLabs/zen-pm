-- Per-page content rendering for AppView. Each function draws the scrollable
-- body for one page and returns its max_scroll. Takes the AppView instance for
-- shared state and hitbox registration.

local Cards = require("ui/cards")
local Constants = require("zenpm_constants")
local I18n = dofile(Constants.PLUGIN_DIR .. "/i18n.lua")
local Images = require("ui/images")
local InlineIcons = require("ui/inline_icon_map")
local Markdown = require("ui/markdown")
local MarkdownRenderer = require("ui/markdown_renderer")
local Models = require("models")
local P = require("ui/primitives")
local Scroll = require("ui/scroll")
local Theme = require("ui/theme")
local Util = require("zenpm_util")
local _ = require("gettext")

local Pages = {}
local PACKAGE_ROWS_PER_SCREEN = 4
local PATCH_ROWS_PER_SCREEN = 5
local COMPACT_ROWS_PER_SCREEN = 6

local function ellipsize(value, limit)
    local text = tostring(value or "")
    if text and #text > limit then
        text = text:sub(1, limit)
        text = Util.fixUtf8(text, "") .. "…"
    end
    return text
end

-- A README or release notes that failed to load says why, so it is not taken
-- for a package that has none.
local function content_unavailable_text(failed, missing, reason)
    reason = Util.trim(tostring(reason or ""))
    if reason == "" then
        return missing
    end
    return failed .. " " .. reason
end

local function package_card_height(list_h, gap)
    return math.max(1, math.floor((list_h - gap * (PACKAGE_ROWS_PER_SCREEN - 1)) / PACKAGE_ROWS_PER_SCREEN))
end

local function readerbackdrop_rows(view, visible)
    local state = view.app.state
    local readerbackdrop = state.readerbackdrop or {}
    local category = state.current_category or {}
    local source = state.current_repo or {}
    local active = state.page == "category_details" and readerbackdrop.enabled
            and (category.id == "screensavers" or category.id == "wallpapers")
        or state.page == "source_details" and source.name == Constants.REPO_READERBACKDROP_NAME
    local page = tonumber(readerbackdrop.page) or 1
    local total_pages = tonumber(readerbackdrop.total_pages)
    if not active then return visible end
    local total = readerbackdrop.total
        or (state.page == "category_details" and category.id == "wallpapers" and 10 or 2085)
    local rows = {}
    local loaded = 0
    for _i, pkg in ipairs(visible or {}) do
        if pkg.repo ~= Constants.REPO_READERBACKDROP_NAME or readerbackdrop.package_ids or loaded < page * 24 then
            table.insert(rows, pkg)
            if pkg.repo == Constants.REPO_READERBACKDROP_NAME then loaded = loaded + 1 end
        end
    end
    if not total_pages or page < total_pages then
        table.insert(rows, {
            readerbackdrop_load_more = true,
            subtitle = string.format(_("%d of %s loaded"), loaded, tostring(total)),
        })
    end
    return rows
end

local function draw_readerbackdrop_load_more(view, bb, item, x, y, w, h, group, index, count)
    local callback = function() view.app:load_more_readerbackdrop() end
    Cards.compact(view, bb, x, y, w, {
        height = h,
        icon = Images.asset("downloads.svg"),
        icon_fallback = "+",
        title = item.name or view.app.state.page == "category_details" and view.app.state.current_category
            and view.app.state.current_category.id == "wallpapers"
            and _("Load more wallpapers") or _("Load more screensavers"),
        subtitle = item.subtitle,
        callback = callback,
        hit_id = "readerbackdrop-load-more",
        focus = {
            id = "readerbackdrop-load-more",
            focus_type = "package",
            focus_column = "main",
            focus_content = true,
            focus_primary = true,
            list_group = group,
            list_index = index,
            list_count = count,
        },
    })
end

local function patch_row_height(list_h, gap)
    return math.max(Theme.metrics().touch_min, math.floor((list_h - gap * (PATCH_ROWS_PER_SCREEN - 1)) / PATCH_ROWS_PER_SCREEN))
end

local function compact_row_height(list_h, gap, rows_per_screen)
    local m = Theme.metrics()
    rows_per_screen = math.max(1, tonumber(rows_per_screen) or COMPACT_ROWS_PER_SCREEN)
    return math.max(m.touch_min, math.min(m.category_h,
        math.floor((list_h - gap * (rows_per_screen - 1)) / rows_per_screen)))
end

local function patch_asset_meta(asset)
    local parts = {}
    local arch = Util.trim(tostring(asset.arch or ""))
    if arch ~= "" and arch:lower() ~= "any" then
        table.insert(parts, arch)
    end
    local size = tonumber(asset.size)
    if size and size > 0 then
        table.insert(parts, tostring(math.floor((size + 1023) / 1024)) .. " KB")
    end
    return table.concat(parts, " • ")
end

function Pages.error(view, bb, x, y, w, h, message)
    local m = Theme.metrics()
    local pad = m.pad
    local button_h = Theme.scale(46)
    local gap = Theme.scale(10)
    local button_w = math.floor((w - pad * 2 - gap) / 2)
    local button_y = y + h - button_h - Theme.scale(18)
    local platform = view.app.daemon:detect_platform()
    local abi = nil
    if platform == "kindle" or platform == "kobo" then
        abi = tostring(view.app.daemon:ereader_backend_suffix())
    end

    P.text(bb, message, x + pad, y + Theme.scale(16), w - pad * 2, "default", { color = Theme.muted })
    if abi then
        P.text(bb, _("Detected ABI: ") .. abi, x + pad, button_y - Theme.scale(34), w - pad * 2, "small", { color = Theme.muted })
    end
    P.box(bb, x + pad, button_y, button_w, button_h, { background = Theme.button_bg, border_color = Theme.button_bg, radius = math.floor(button_h / 2) })
    P.center_text_box(bb, _("Retry"), x + pad, button_y, button_w, button_h, "small", { bold = true, color = Theme.button_text })
    local retry_callback = function()
        view.app:start_backend_then_reload()
    end
    P.hit(view, x + pad, button_y, button_w, button_h, retry_callback, "retry-backend", nil, math.floor(button_h / 2))
    P.focus_control(view, bb, "retry-backend", x + pad, button_y, button_w, button_h, retry_callback, { inverse = true, radius = math.floor(button_h / 2) })

    local quit_x = x + pad + button_w + gap
    P.box(bb, quit_x, button_y, button_w, button_h, { background = Theme.button_bg, border_color = Theme.button_bg, radius = math.floor(button_h / 2) })
    P.center_text_box(bb, _("Quit"), quit_x, button_y, button_w, button_h, "small", { bold = true, color = Theme.button_text })
    local quit_callback = function()
        view.app:quit()
    end
    P.hit(view, quit_x, button_y, button_w, button_h, quit_callback, "quit", nil, math.floor(button_h / 2))
    P.focus_control(view, bb, "quit", quit_x, button_y, button_w, button_h, quit_callback, { inverse = true, radius = math.floor(button_h / 2) })
    Scroll.set_list_bounds(view, x, y, w, h, h)
end

function Pages.featured(view, bb, x, y, w, h, scroll)
    local m = Theme.metrics()
    local pad = m.pad
    local list = view.app.state.featured_packages or {}
    local list_y = y + Theme.scale(8)
    local list_h = h - Theme.scale(8)
    if #list == 0 then
        P.text(bb, _("Loading packages, please wait"), x + pad, list_y, w - pad * 2, "default", { color = Theme.muted })
        Scroll.set_list_bounds(view, x, list_y, w, list_h, m.featured_h + m.card_gap)
        return 0
    end
    local bottom_inset = Theme.scale(12)
    local card_h = math.max(1, math.floor((list_h - bottom_inset - m.card_gap) / 2))
    return Scroll.scrolled_list(view, bb, list, x, list_y, w, list_h, scroll, card_h, m.card_gap, function(pkg, cy, scrollable, index, count)
        local gutter = scrollable and Theme.scale(14) or 0
        Cards.featured(view, bb, pkg, x + pad, cy, w - pad * 2 - gutter, {
            height = card_h,
            focus_group = "featured",
            focus_index = index,
            focus_count = count,
        })
    end, true)
end

function Pages.packages_page(view, bb, x, y, w, h, scroll, title, kind, visible, total, query)
    local m = Theme.metrics()
    local pad = m.pad
    local cy = y
    local list_y = cy
    local list_h = h - (list_y - y) - Theme.scale(8)
    local card_h = package_card_height(list_h, m.card_gap)
    local rows = readerbackdrop_rows(view, visible)
    if kind == "installed" and not view.app.state.installed_folder and (not query or query == "") then
        local installed_rows = {}
        for _i, pkg in ipairs(rows) do table.insert(installed_rows, pkg) end
        for _i, id in ipairs({ "screensavers", "wallpapers" }) do
            local category = Models.category_for_id(id)
            local folder_packages = Models.filter_packages_by_category(total, id)
            local has_update = false
            for _j, pkg in ipairs(folder_packages) do
                if pkg.update_available and not pkg.update_ignored then
                    has_update = true
                    break
                end
            end
            table.insert(installed_rows, {
                installed_folder = category,
                count = #folder_packages,
                has_update = has_update,
            })
        end
        rows = installed_rows
    end
    if #rows == 0 then
        local msg = _("No packages found. Try Refresh.")
        if kind == "installed" then
            msg = view.app.state.installed_folder and _("No packages found for this category.")
                or query and query ~= "" and _("No installed packages match the filter.")
                or _("No packages installed. Browse Search to find packages.")
        elseif kind == "category" then
            msg = query and query ~= "" and _("No packages match the filter.") or _("No packages found for this category.")
        elseif kind == "readerbackdrop" then
            msg = view.app.state.readerbackdrop.groups.kind == "tags" and _("No tags match the filter.")
                or _("No collections match the filter.")
        elseif query and query ~= "" then
            msg = _("No packages match the filter.")
        end
        P.text(bb, msg, x + pad, list_y, w - pad * 2, "default", { color = Theme.muted })
        Scroll.set_list_bounds(view, x, list_y, w, list_h, card_h + m.card_gap)
        return 0
    end
    return Scroll.scrolled_list(view, bb, rows, x, list_y, w, list_h, scroll, card_h, m.card_gap, function(pkg, row_y, scrollable, index, count)
        local gutter = scrollable and Theme.scale(14) or 0
        if pkg.readerbackdrop_group then
            local callback = function()
                if pkg.readerbackdrop_group == "tags" then
                    view.app:set_readerbackdrop_category(pkg.id)
                else
                    view.app:set_readerbackdrop_collection(pkg.id ~= "" and pkg or nil)
                end
            end
            local id = "readerbackdrop-group:" .. tostring(pkg.id)
            Cards.compact(view, bb, x + pad, row_y, w - pad * 2 - gutter, {
                height = card_h,
                icon = Images.asset("packages.svg"),
                title = pkg.name,
                subtitle = tonumber(pkg.count) and tostring(pkg.count) .. " " .. _("images") or "",
                right_icon = Images.asset("chevron.right.svg"),
                callback = callback,
                hit_id = id,
                focus = {
                    id = id,
                    focus_type = "package",
                    focus_column = "main",
                    focus_content = true,
                    focus_primary = true,
                    list_group = kind,
                    list_index = index,
                    list_count = count,
                },
            })
            return
        end
        if pkg.installed_folder then
            local category = pkg.installed_folder
            local callback = function() view.app:show_installed(category.id) end
            Cards.compact(view, bb, x + pad, row_y, w - pad * 2 - gutter, {
                height = card_h,
                icon = Images.asset(category.icon),
                title = Models.category_label(category),
                subtitle = tostring(pkg.count) .. " " .. _("packages")
                    .. (pkg.has_update and " · " .. _("Update available") or ""),
                right_icon = Images.asset("chevron.right.svg"),
                callback = callback,
                hit_id = "installed-folder:" .. category.id,
                focus = {
                    id = "installed-folder:" .. category.id,
                    focus_type = "package",
                    focus_column = "main",
                    focus_content = true,
                    focus_primary = true,
                    list_group = kind,
                    list_index = index,
                    list_count = count,
                },
            })
            return
        end
        if pkg.readerbackdrop_load_more then
            draw_readerbackdrop_load_more(view, bb, pkg, x + pad, row_y, w - pad * 2 - gutter, card_h, kind, index, count)
            return
        end
        local image_kind = kind == "installed" and (pkg.category == "screensavers" and _("Screensaver")
            or pkg.category == "wallpapers" and _("Wallpaper")) or nil
        Cards.package(view, bb, pkg, x + pad, row_y, w - pad * 2 - gutter, {
            height = card_h,
            meta_suffix = image_kind or (kind == "search"
                or (kind == "installed" and pkg.update_available and not pkg.update_ignored))
                and Models.friendly_published_at(pkg) or nil,
            focus_group = kind,
            focus_index = index,
            focus_count = count,
        })
    end, true)
end

local function queue_action_text(action)
    if action == "uninstall" then return _("Uninstall") end
    if action == "update" then return _("Update") end
    if action == "downgrade" then return _("Downgrade") end
    if action == "reinstall" then return _("Reinstall") end
    return _("Install")
end

local function queue_action_icon(action)
    if action == "uninstall" then return "uninstall.svg" end
    if action == "reinstall" then return "reinstall.svg" end
    if action == "install" then return "download.svg" end
    if action == "downgrade" then return "downgrade.svg" end
    return "upgrade.svg"
end

local function queue_version(value)
    value = tostring(value or "")
    if value == "" then return "v?" end
    if value:lower():gsub("^[vV]", "") == "source" then return "source" end
    return value:match("^[vV]") and value or "v" .. value
end

local function queue_version_line(entry)
    local pkg = entry.pkg or {}
    if pkg.repo == Constants.REPO_READERBACKDROP_NAME then
        return string.format(_("%s screensaver"), queue_action_text(entry.action))
    end
    local current = pkg.installed and (pkg.installed_version or pkg.version) or nil
    if entry.is_patch then
        current = pkg.installed_version or pkg.version
    end
    local text = queue_action_text(entry.action) .. " " .. queue_version(current)
    if entry.action == "update" or entry.action == "downgrade" then
        local target = entry.release or pkg.latest_version or pkg.version
        text = text .. "  →  " .. queue_version(target)
    elseif entry.action == "install" then
        local target = entry.release or pkg.latest_version or pkg.version
        text = queue_action_text(entry.action) .. " " .. queue_version(target)
    end
    return text
end

function Pages.queue(view, bb, x, y, w, h, scroll)
    local m = Theme.metrics()
    local pad = m.pad
    local entries = view.app.state.queue or {}
    local list_y = y + Theme.scale(8)
    local list_h = h - (list_y - y) - Theme.scale(8)
    if #entries == 0 then
        P.text(bb, _("No queued operations."), x + pad, list_y, w - pad * 2, "default", { color = Theme.muted })
        Scroll.set_list_bounds(view, x, list_y, w, list_h, m.card_h + m.card_gap)
        return 0
    end
    local row_h = compact_row_height(list_h, m.card_gap)
    return Scroll.scrolled_list(view, bb, entries, x, list_y, w, list_h, scroll, row_h, m.card_gap, function(entry, row_y, scrollable, index, count)
        local gutter = scrollable and Theme.scale(14) or 0
        local row_x = x + pad
        local row_w = w - pad * 2 - gutter
        Cards.compact(view, bb, row_x, row_y, row_w, {
            height = row_h,
            icon = view.app:package_icon_file(entry.pkg),
            icon_fallback = "?",
            title = entry.name or _("Package"),
            subtitle = queue_version_line(entry),
            subtitle_color = Theme.ink,
            right_icon = Images.asset(queue_action_icon(entry.action)),
            callback = function() view.app:show_queue_entry_modify(entry) end,
            hit_id = "queue-entry:" .. tostring(entry.key),
            focus = {
                id = "queue-entry:" .. tostring(entry.key),
                focus_type = "queue_entry",
                focus_column = "main",
                focus_content = true,
                focus_primary = true,
                list_group = "queue",
                list_index = index,
                list_count = count,
            },
        })
    end)
end

function Pages.sources(view, bb, x, y, w, h, scroll)
    local m = Theme.metrics()
    local pad = m.pad
    local list_y = y + Theme.scale(8)
    local list_h = h - Theme.scale(12)
    local repos = view.app.state.repos or {}
    if #repos == 0 then
        P.text(bb, _("No repositories configured."), x + pad, list_y, w - pad * 2, "default", { color = Theme.muted })
        Scroll.set_list_bounds(view, x, list_y, w, list_h, m.repo_h + m.card_gap)
        return 0
    end
    return Scroll.scrolled_list(view, bb, repos, x, list_y, w, list_h, scroll, m.repo_h, m.card_gap, function(repo, row_y, _scrollable, index, count)
        Cards.source(view, bb, repo, x + pad, row_y, w - pad * 2, {
            focus_group = "sources",
            focus_index = index,
            focus_count = count,
        })
    end)
end

function Pages.categories(view, bb, x, y, w, h, scroll)
    local m = Theme.metrics()
    local pad = m.pad
    local gap = 0
    local categories = view.app.state.visible_categories or {}
    local query = view.app.state.filters.categories
    local cy = y + Theme.scale(8)
    local list_y = cy
    local list_h = h - (list_y - y) - Theme.scale(8)
    if #categories == 0 then
        local msg = query and query ~= "" and _("No categories match the filter.") or _("No categories found.")
        P.text(bb, msg, x + pad, list_y, w - pad * 2, "default", { color = Theme.muted })
        Scroll.set_list_bounds(view, x, list_y, w, list_h, m.category_h + m.card_gap)
        return 0
    end
    -- The list renderer omits partially clipped rows, so fit the complete
    -- category set whenever the device has enough room above touch_min.
    local row_h = compact_row_height(
        list_h, gap, math.max(COMPACT_ROWS_PER_SCREEN, #categories))
    return Scroll.scrolled_list(view, bb, categories, x, list_y, w, list_h, scroll, row_h, gap, function(category, row_y, scrollable, index, count)
        local gutter = scrollable and Theme.scale(14) or 0
        Cards.category(view, bb, category, x, row_y, w - gutter, {
            height = row_h,
            top_divider = index == 1,
            focus = {
                id = "category:" .. tostring(category.id),
                focus_type = "category",
                focus_column = "main",
                focus_content = true,
                focus_primary = true,
                list_group = "categories",
                list_index = index,
                list_count = count,
            },
        })
    end)
end

local function advanced_settings_rows(view)
    local function toggle(callback)
        return function()
            callback(view.app)
            view:refresh()
        end
    end
    local function token_status()
        local value = view.app:github_token()
        if value == "" then return _("Not set") end
        return #value <= 4 and "••••" or "••••" .. value:sub(-4)
    end
    local rows = {
        {
            text = _("Only show installable packages"),
            toggle = true,
            value = function() return view.app.state.filter_installable end,
            callback = function() view.app:toggle_filter_installable() end,
        },
        {
            text = _("Queue mode"),
            toggle = true,
            value = function() return view.app.state.advanced end,
            callback = toggle(view.app.toggle_advanced),
        },
        {
            text = _("Always manually pick version"),
            toggle = true,
            value = function() return view.app.state.manual_version_picker end,
            callback = toggle(view.app.toggle_manual_version_picker),
        },
        {
            text = _("Show all builds"),
            toggle = true,
            value = function() return view.app.state.show_all_builds end,
            callback = toggle(view.app.toggle_show_all_builds),
        },
        {
            text = _("Fetch releases directly from GitHub"),
            toggle = true,
            value = function() return view.app.state.direct_github end,
            callback = toggle(view.app.toggle_direct_github),
        },
        {
            text = _("GitHub token"),
            value = token_status,
            callback = function() view.app:prompt_github_token() end,
        },
    }
    if view.app.daemon:detect_platform() == "kindle" and view.app.daemon:kindle_homepage_install_supported() then
        rows[#rows + 1] = {
            text = _("Install to Kindle homepage"),
            icon = "download",
            callback = function() view.app:install_to_kindle_homepage() end,
        }
    end
    if not view.app.daemon:is_android() and not view.app.daemon:is_pocketbook() then
        rows[#rows + 1] = {
            text = _("Install command-line interface"),
            callback = function() view.app:install_cli() end,
        }
    end
    return rows
end

local function updates_settings_rows(view)
    local function toggle(callback)
        return function()
            callback(view.app)
            view:refresh()
        end
    end
    local rows = {
        {
            text = _("Beta updates"),
            toggle = true,
            value = function() return view.app.state.beta_updates end,
            callback = toggle(view.app.toggle_beta_updates),
        },
    }
    if view.app.state.alpha_updates_unlocked then
        rows[#rows + 1] = {
            text = _("Alpha updates"),
            toggle = true,
            value = function() return view.app.state.alpha_updates end,
            callback = toggle(view.app.toggle_alpha_updates),
        }
    end
    rows[#rows + 1] = {
        text = _("Current version"),
        value = function() return "v" .. view.app:current_version() end,
        callback = function()
            if view.app:tap_update_version() then view:refresh() end
        end,
    }
    rows[#rows + 1] = {
        text = _("Update ZenPM"),
        callback = function() view.app:start_update() end,
    }
    return rows
end

local function about_settings_rows(view)
    local rows = {
        { text = _("ZenPM") },
        { text = _("Version: ") .. view.app:current_version() },
        { text = _("Platform: ") .. tostring(view.app:package_platforms()) },
    }
    local platform = view.app.daemon:detect_platform()
    if platform == "kindle" or platform == "kobo" or platform == "ereader" then
        rows[#rows + 1] = { text = _("ABI: ") .. tostring(view.app.daemon:ereader_backend_suffix()) }
    end
    rows[#rows + 1] = { text = _("Author: Anthony Gress (ZenLabs)") }
    return rows
end

function Pages.settings(view, bb, x, y, w, h, scroll)
    local m = Theme.metrics()
    local gap = 0
    local row_h = math.max(m.touch_min, Theme.scale(69))
    local page = view.app.state.page
    local advanced = page == "advanced_settings"
    local updates = page == "updates_settings"
    local about = page == "about_settings"
    local rows = advanced and advanced_settings_rows(view)
        or updates and updates_settings_rows(view)
        or about and about_settings_rows(view) or {
        { text = _("Scan installed plugins"), icon = "scan_plugins", callback = function() view.app:scan_installed_plugins() end },
        {
            text = _("Font size"),
            icon = "title",
            value = function() return tostring(view.app.state.base_font_size) end,
            callback = function() view.app:prompt_base_font_size() end,
        },
        {
            text = _("Show README images"),
            icon = "wallpaper",
            toggle = true,
            value = function() return view.app.state.show_readme_images end,
            callback = function() view.app:toggle_readme_images() end,
        },
        {
            text = _("Advanced"),
            icon = "settings_advanced",
            submenu = true,
            callback = function() view.app:show_advanced_settings() end,
        },
        {
            text = _("Updates"),
            icon = "upgrade",
            submenu = true,
            callback = function() view.app:show_updates_settings() end,
        },
        {
            text = _("About"),
            icon = "details",
            submenu = true,
            callback = function() view.app:show_about() end,
        },
    }
    if not advanced and not updates and not about and view.app:kindle_scriptlets_available() then
        table.insert(rows, 3, {
            text = _("Show Kindle Scriptlets"),
            icon = "plugin",
            toggle = true,
            value = function() return view.app.state.show_kindle_scriptlets end,
            callback = function() view.app:toggle_kindle_scriptlets() end,
        })
    end
    local list_y = y
    local list_h = h
    local divider_h = math.max(1, Theme.scale(1))
    local settings_left = Theme.scale(25)
    local settings_icon_w = Theme.scale(62)
    local settings_icon_gap = Theme.scale(5)
    local text_inset = settings_left + settings_icon_w + settings_icon_gap
    local settings_icon_size = Theme.font_scale(28)
    return Scroll.scrolled_list(view, bb, rows, x, list_y, w, list_h, scroll, row_h, gap, function(row, row_y, scrollable, index, count)
        local gutter = scrollable and Theme.scale(14) or 0
        local row_x = x
        local row_w = w - gutter
        P.box(bb, row_x, row_y, row_w, row_h, { border = false, radius = false })
        P.rect(bb, row_x, row_y + row_h - divider_h, row_w, divider_h, Theme.soft)
        if row.icon then
            InlineIcons.paint(bb, row.icon, row_x + settings_left, row_y,
                settings_icon_w, row_h, { size = settings_icon_size })
        end
        local value = row.value and row.value() or nil
        local checkbox = row.toggle
        local has_caret = row.submenu == true
        local toggle_w = Theme.scale(51)
        local toggle_h = Theme.scale(25)
        local caret_size = Theme.scale(25)
        local right_padding = Theme.scale(5)
        local value_w = value ~= nil and math.min(
            math.max(1, row_w - text_inset - right_padding - Theme.scale(5)),
            math.max(toggle_w + Theme.scale(10) + caret_size, P.text_size(value, row_w, "small").w)) or 0
        local right_size = has_caret and { w = caret_size }
            or checkbox and { w = toggle_w + Theme.scale(10) + caret_size }
            or value ~= nil and { w = value_w }
            or { w = 0 }
        local text_w = math.max(1,
            row_w - text_inset - right_padding - right_size.w - Theme.scale(5))
        P.vcenter_text(bb, row.text, row_x + text_inset, row_y, text_w, row_h, "small")
        local right_x = row_x + row_w - right_padding - right_size.w
        if checkbox then
            P.zen_toggle(bb, right_x, row_y + math.floor((row_h - toggle_h) / 2), toggle_w, toggle_h, value == true)
        elseif has_caret then
            P.image(bb, Images.asset("chevron.right.svg"), right_x,
                row_y + math.floor((row_h - caret_size) / 2), caret_size, caret_size,
                { is_icon = true })
        elseif value ~= nil then
            P.vcenter_text(bb, value, right_x, row_y, right_size.w, row_h, "small", { color = Theme.ink })
        end
        if row.callback then
            P.hit(view, row_x, row_y, row_w, row_h, row.callback, "setting:" .. row.text)
            P.focus_control(view, bb, "setting:" .. row.text, row_x, row_y, row_w, row_h, row.callback, {
                focus_type = "setting",
                focus_column = "main",
                focus_content = true,
                focus_primary = true,
                list_group = "settings",
                list_index = index,
                list_count = count,
            })
        end
    end)
end

Pages.advanced_settings = Pages.settings
Pages.updates_settings = Pages.settings
Pages.about_settings = Pages.settings

function Pages.source_details(view, bb, x, y, w, h, scroll)
    local m = Theme.metrics()
    local pad = m.pad
    local cy = y + Theme.scale(4)
    local visible = view.app.state.visible_packages or {}
    local list_y = cy
    local list_h = h - (list_y - y) - Theme.scale(8)
    local card_h = package_card_height(list_h, m.card_gap)
    if #visible == 0 then
        P.text(bb, _("No packages found for this source."), x + pad, list_y, w - pad * 2, "default", { color = Theme.muted })
        Scroll.set_list_bounds(view, x, list_y, w, list_h, card_h + m.card_gap)
        return 0
    end
    local rows = readerbackdrop_rows(view, visible)
    return Scroll.scrolled_list(view, bb, rows, x, list_y, w, list_h, scroll, card_h, m.card_gap, function(pkg, row_y, scrollable, index, count)
        local gutter = scrollable and Theme.scale(14) or 0
        if pkg.readerbackdrop_load_more then
            draw_readerbackdrop_load_more(view, bb, pkg, x + pad, row_y, w - pad * 2 - gutter, card_h, "source", index, count)
            return
        end
        Cards.package(view, bb, pkg, x + pad, row_y, w - pad * 2 - gutter, {
            height = card_h,
            focus_group = "source",
            focus_index = index,
            focus_count = count,
        })
    end, true)
end

-- Parsed README and release notes, kept across paints so a page turn does not re-parse
-- the whole document; the renderer also reuses measurements only for the same blocks.
local readme_parse = {}

local function readme_markdown_blocks(readme)
    if readme_parse.text ~= readme then
        readme_parse = { text = readme, blocks = Markdown.parse(readme) }
    end
    return readme_parse.blocks
end

local release_notes_parse = {}

local function release_notes_markdown_blocks(release_notes)
    -- Date lines are localized and relative ("3 days ago"): rebuild them on a new day or language.
    local day = os.date("!%Y-%m-%d", os.time())
    local lang = I18n.get_lang()
    local cached = release_notes_parse
    if cached.text == release_notes and cached.day == day and cached.lang == lang then
        return cached.blocks
    end
    local blocks = {}
    for _i, block in ipairs(Markdown.parse(release_notes)) do
        local tag, date
        if block.kind == "heading" then
            tag, date = block.text:match("^(.+) · (%d%d%d%d%-%d%d%-%d%d)%s*$")
            if date then block.text = tag end
        end
        table.insert(blocks, block)
        if date then
            local relative = Models.friendly_published_at({ published_at = date .. "T00:00:00Z" })
            table.insert(blocks, {
                kind = "paragraph", role = "tiny", plain = true,
                text = Models.localized_date(date) .. (relative ~= "" and " (" .. relative .. ")" or ""),
            })
        end
    end
    release_notes_parse = { text = release_notes, day = day, lang = lang, blocks = blocks }
    return blocks
end

function Pages.package_details(view, bb, x, y, w, h, scroll)
    local m = Theme.metrics()
    local pad = m.pad
    local pkg = view.app.state.current_package or {}
    local cy = y + Theme.scale(8)
    local panel_h = h - Theme.scale(30)
    local panel_x = x + pad
    local panel_w = w - pad * 2
    P.box(bb, panel_x, cy, panel_w, panel_h)
    local inner_x = x + pad + Theme.scale(12)
    local inner_w = w - pad * 2 - Theme.scale(24)
    local iy = cy + Theme.scale(12)
    local is_image_asset = Models.is_image_asset_package(pkg)
    local show_featured_at_top = pkg.featured_image
        and not Models.is_font_package(pkg)
        and not is_image_asset
        and not view.app.state.details_featured_expanded
        and (tonumber(scroll) or 0) <= 0
    view.package_details_featured_visible = show_featured_at_top
    if show_featured_at_top then
        local art_h = m.featured_h - Theme.scale(118)
        local border = Theme.scale(2)
        if not P.image_zoomed_masked(bb, view.app:package_featured_file(pkg), panel_x + border, cy + border, panel_w - border * 2, art_h - border, 1.1, {
            is_icon = false,
            outer_bounds = { x = panel_x, y = cy, w = panel_w, h = panel_h },
            mask_bounds = { x = panel_x + border, y = cy + border, w = panel_w - border * 2, h = panel_h - border * 2 },
        }) then
            P.center_text(bb, _("Featured"), panel_x, cy + Theme.scale(60), panel_w, "heading", { bold = true, color = Theme.muted })
        end
        iy = cy + art_h
        P.rect(bb, panel_x + Theme.scale(2), iy, panel_w - Theme.scale(4), Theme.scale(1), Theme.border)
        iy = iy + Theme.scale(10)
    end
    local summary_h = Theme.scale(92)
    Cards.package(view, bb, pkg, inner_x, iy, inner_w, {
        height = summary_h,
        show_title = false,
        second_line = pkg.github_latest_version and (_("Latest on GitHub: ") .. pkg.github_latest_version
            .. " · " .. _("By ") .. I18n.dynamic_or(pkg.author, "?"))
            or (_("By ") .. I18n.dynamic_or(pkg.author, "?")),
        text_gap = Theme.scale(6),
        border = false,
        focus_group = "package_details",
        focus_index = 1,
        focus_count = 1,
    })
    local card_bottom = iy + summary_h
    local description_y = card_bottom + Theme.scale(18)
    local divider_y = card_bottom + math.floor((description_y - card_bottom) / 2)
    P.rect(bb, panel_x + Theme.scale(2), divider_y, panel_w - Theme.scale(4), Theme.scale(1), Theme.soft)
    iy = description_y
    local is_font = Models.is_font_package(pkg)
    local readme_blocks = {}
    if not is_image_asset or Util.trim(tostring(pkg.description or "")) ~= "" then
        table.insert(readme_blocks, { kind = "heading", level = 2, text = _("Description"), plain = true })
        table.insert(readme_blocks, {
            kind = "paragraph",
            text = I18n.dynamic_or(pkg.description, _("No description available.")),
            plain = true,
        })
    end
    if not is_font and not is_image_asset then
        local readme = tostring(pkg.readme or "")
        table.insert(readme_blocks, { kind = "heading", level = 2, text = _("README"), plain = true })
        if readme == "" then
            table.insert(readme_blocks, {
                kind = "paragraph",
                text = content_unavailable_text(_("Could not load the README."), _("No README available."), pkg.readme_error),
                plain = true,
            })
        else
            for _i, block in ipairs(readme_markdown_blocks(readme)) do
                table.insert(readme_blocks, block)
            end
        end
    end
    if is_font and pkg.featured_image and pkg.featured_image ~= "" then
        table.insert(readme_blocks, {
            kind = "image",
            alt = I18n.dynamic_or(pkg.name, _("Font preview")),
            url = pkg.featured_image,
        })
    elseif is_image_asset and view.app.state.show_readme_images ~= false
            and pkg.icon_url and pkg.icon_url ~= "" then
        table.insert(readme_blocks, {
            kind = "image",
            alt = I18n.dynamic_or(pkg.name, ""),
            url = pkg.icon_url,
            max_height = Theme.scale(480),
        })
    end
    local assets = Models.package_assets(pkg)
    local asset_tab = Models.asset_details_tab(pkg)
    local show_patch_tab = asset_tab ~= nil and #assets > 0
    local show_release_notes_tab = Models.has_release_notes(pkg, view.app.state.beta_updates or view.app.state.alpha_updates)
    local details_tab = view.app.state.details_tab or "readme"
    if details_tab == "release_notes" and not show_release_notes_tab then
        details_tab = "readme"
    elseif details_tab == asset_tab and not show_patch_tab then
        details_tab = "readme"
    elseif details_tab ~= "release_notes" and details_tab ~= asset_tab then
        details_tab = "readme"
    end
    local tabs = {
        { id = "readme", label = _("README") },
    }
    if show_release_notes_tab then
        table.insert(tabs, { id = "release_notes", label = _("Release Notes") })
    end
    if show_patch_tab then
        table.insert(tabs, { id = asset_tab, label = Models.is_icon_pack_package(pkg) and _("Icon Packs") or _("Patches") })
    end
    if #tabs > 1 then
        local tab_h = Theme.scale(38)
        local gap = Theme.scale(8)
        local tab_w = math.floor((inner_w - gap * (#tabs - 1)) / #tabs)
        local function draw_tab(index, id, label, tx, tw)
            local selected = details_tab == id
            P.box(bb, tx, iy, tw, tab_h, {
                background = selected and Theme.button_bg or Theme.panel,
                border_color = Theme.border,
                radius = math.floor(tab_h / 2),
            })
            P.center_text_box(bb, label, tx, iy, tw, tab_h, "small", {
                color = selected and Theme.button_text or Theme.ink,
            })
            local callback = function()
                view.app:set_package_details_tab(id)
            end
            local focus_id = "details-tab:" .. id
            P.hit(view, tx, iy, tw, tab_h, callback, focus_id, nil, math.floor(tab_h / 2))
            P.focus_control(view, bb, focus_id, tx, iy, tw, tab_h, callback, {
                focus_type = "details_tab",
                focus_column = index,
                inverse = selected,
                radius = math.floor(tab_h / 2),
            })
        end
        local tab_x = inner_x
        for index, tab in ipairs(tabs) do
            local width = index == #tabs and inner_x + inner_w - tab_x or tab_w
            draw_tab(index, tab.id, tab.label, tab_x, width)
            tab_x = tab_x + width + gap
        end
        iy = iy + tab_h + Theme.scale(14)
    end
    local content_h = cy + panel_h - Theme.scale(14) - iy
    if content_h <= 0 then
        Scroll.set_list_bounds(view, panel_x, cy, panel_w, panel_h, panel_h)
        return 0
    end
    if details_tab == asset_tab and show_patch_tab then
        local gap = Theme.scale(8)
        local row_h = patch_row_height(content_h, gap)
        local list_w = inner_w
        local max_scroll = Scroll.scrolled_list(view, bb, assets, inner_x, iy, list_w, content_h, scroll, row_h, gap, function(asset, row_y, _scrollable, index, count)
            local gutter = Theme.scale(30)
            local row_w = list_w - gutter
            P.box(bb, inner_x, row_y, row_w, row_h)
            local text_x = inner_x + Theme.scale(10)
            local text_w = row_w - Theme.scale(20)
            local installed = Models.patch_file_installed(pkg, tostring(asset.asset or ""))
            local label = ellipsize(asset.asset, 70)
            if installed then
                label = label .. "  " .. _("(installed)")
            end
            P.text(bb, label, text_x, row_y + Theme.scale(8), text_w, "small", { bold = true })
            local meta = patch_asset_meta(asset)
            if meta ~= "" then
                P.text(bb, meta, text_x, row_y + Theme.scale(32), text_w, "tiny", { color = Theme.muted })
            end
            local callback = function()
                view.app:confirm_package_asset_action(pkg, asset, function()
                    view.app:reload_current_page()
                end)
            end
            local focus_id = asset_tab .. ":" .. tostring(asset.asset or "")
            P.hit(view, inner_x, row_y, row_w, row_h, callback, focus_id)
            P.focus_control(view, bb, focus_id, inner_x, row_y, row_w, row_h, callback, {
                focus_type = "patch",
                focus_column = "main",
                focus_content = true,
                focus_primary = true,
                list_group = "patches",
                list_index = index,
                list_count = count,
            })
        end)
        return max_scroll
    end
    local viewport_inset = Theme.scale(6)
    local paragraph_w = inner_w - Theme.scale(24)
    local readme_base_url = pkg.readme_base_url or Markdown.base_url(pkg.readme_url)
    local content_blocks = readme_blocks
    local content_link_base_url = Markdown.source_base_url(pkg.source)
    if content_link_base_url == "" then
        content_link_base_url = readme_base_url
    end
    local content_image_base_url = pkg.readme_image_base_url
    local content_image_refs = pkg.readme_image_refs
    if not content_image_base_url or content_image_base_url == "" then
        content_image_base_url = Markdown.public_image_base_url(pkg.source)
    end
    if content_image_base_url == "" then
        content_image_base_url = readme_base_url
    end
    if details_tab == "release_notes" then
        local release_notes = tostring(pkg.release_notes or "")
        if release_notes == "" then
            local message = content_unavailable_text(
                _("Could not load the release notes."), _("No release notes available."), pkg.release_notes_error)
            content_blocks = { { kind = "paragraph", text = message, plain = true } }
        else
            content_blocks = release_notes_markdown_blocks(release_notes)
        end
        content_link_base_url = tostring(pkg.release_notes_base_url or "")
        if content_link_base_url == "" then
            content_link_base_url = Markdown.source_base_url(pkg.source)
        end
        content_image_base_url = tostring(pkg.release_notes_image_base_url or "")
        if content_image_base_url == "" then
            content_image_base_url = Markdown.public_image_base_url(pkg.source)
        end
        if content_image_base_url == "" then
            content_image_base_url = content_link_base_url
        end
        content_image_refs = nil
    end
    local viewport_y = iy + viewport_inset
    local viewport_h = math.max(1, content_h - viewport_inset * 2)
    local max_scroll = MarkdownRenderer.render(view, bb, content_blocks, content_link_base_url, content_image_base_url, inner_x, viewport_y, paragraph_w, viewport_h, scroll, content_image_refs)
    Scroll.set_list_bounds(view, inner_x, viewport_y, inner_w, viewport_h, Theme.scale(96))
    P.focus_control(view, bb, "details-content", inner_x, viewport_y, inner_w, viewport_h, nil, {
        focus_type = "scroll_content",
        focus_content = true,
    })
    return max_scroll
end

function Pages.debug(view, bb, x, y, w, h, scroll)
    local m = Theme.metrics()
    local pad = m.pad
    local cy = y + Theme.scale(8)
    local panel_h = h - Theme.scale(16)
    P.box(bb, x + pad, cy, w - pad * 2, panel_h)
    local lines = view.app.state.log_lines or {}
    local inner_x = x + pad + Theme.scale(12)
    local inner_y = cy + Theme.scale(12)
    local inner_w = w - pad * 2 - Theme.scale(24)
    local inner_h = panel_h - Theme.scale(24)
    local line_h = Theme.scale(22)
    Scroll.set_list_bounds(view, inner_x, inner_y, inner_w, inner_h, line_h)
    P.rect(bb, inner_x, inner_y, inner_w, inner_h, Theme.bg)

    local ty = inner_y - scroll
    for _i, line in ipairs(lines) do
        if ty >= inner_y and ty + line_h <= inner_y + inner_h then
            P.text(bb, line, inner_x, ty, inner_w, "mono")
        end
        ty = ty + line_h
    end
    return math.max(0, #lines * line_h - inner_h)
end

return Pages
