-- Shared title bar and per-page toolbar rendering for AppView.

local Images = require("ui/images")
local InlineIcons = require("ui/inline_icon_map")
local Models = require("models")

local Geom = require("ui/geometry")
local Constants = require("zenpm_constants")
local I18n = dofile(Constants.PLUGIN_DIR .. "/i18n.lua")
local P = require("ui/primitives")
local Theme = require("ui/theme")
local _ = require("gettext")

local Header = {}

local function focus_control(view, bb, id, x, y, w, h, callback, inverse, radius)
    P.focus_control(view, bb, id, x, y, w, h, callback, { inverse = inverse, radius = radius })
end

local function ellipsize(value, limit)
    local title = tostring(value or "")
    if #title > limit then
        title = title:sub(1, limit)
        title = require("zenpm_util").fixUtf8(title, "") .. "…"
    end
    return title
end

local function filtered_count(visible, total, query)
    local count = tostring(#(visible or {}))
    if query and query ~= "" then
        count = count .. "/" .. tostring(#(total or {}))
    end
    return count
end

function Header.page_title(view)
    local state = view.app.state
    local page = state.page
    if page == "home" then
        return _("Featured") .. " (" .. tostring(#(state.featured_packages or {})) .. ")"
    elseif page == "search" then
        return _("Discover") .. " (" .. filtered_count(state.visible_packages, state.discover_packages, state.filters.search) .. ")"
    elseif page == "categories" then
        return _("Categories") .. " (" .. filtered_count(state.visible_categories, state.categories, state.filters.categories) .. ")"
    elseif page == "readerbackdrop_groups" then
        return state.readerbackdrop.groups.kind == "tags" and _("Tags") or _("Collections")
    elseif page == "category_details" then
        local category = state.current_category or {}
        local readerbackdrop = state.readerbackdrop or {}
        if (category.id == "screensavers" or category.id == "wallpapers")
                and readerbackdrop.enabled then
            local selection = readerbackdrop.collection_name
                or category.id == "screensavers" and readerbackdrop.tag ~= "" and readerbackdrop.tag
            return I18n.dynamic_or(category.label, _("Category"))
                .. (selection and ": " .. selection or "") .. " ("
                .. tostring(readerbackdrop.total or (category.id == "wallpapers" and 10 or 2085)) .. ")"
        end
        return I18n.dynamic_or(category.label, _("Category")) .. " ("
            .. filtered_count(state.visible_packages, state.category_packages, state.filters.category) .. ")"
    elseif page == "installed" then
        if state.installed_folder then
            local category = Models.category_for_id(state.installed_folder)
            return Models.category_label(category) .. " (" .. tostring(#(state.visible_packages or {})) .. ")"
        end
        return _("Installed") .. " ("
            .. (state.filters.installed ~= "" and filtered_count(state.visible_packages, state.installed_packages, state.filters.installed)
                or tostring(#(state.installed_packages or {}))) .. ")"
    elseif page == "sources" then
        return _("Sources") .. " (" .. tostring(#(state.repos or {})) .. ")"
    elseif page == "source_details" then
        local repo = state.current_repo or {}
        if repo.name == Constants.REPO_READERBACKDROP_NAME then
            return Models.repo_display_name(I18n.dynamic_or(repo.name, _("Source"))) .. " ("
                .. tostring((state.readerbackdrop or {}).total or 2085) .. ")"
        end
        return Models.repo_display_name(I18n.dynamic_or(repo.name, _("Source"))) .. " ("
            .. tostring(#(state.visible_packages or {})) .. ")"
    elseif page == "package_details" then
        return Models.package_display_name(state.current_package or {}, _("Package Details"))
    elseif page == "queue" then
        return _("Queue") .. " (" .. tostring(view.app:queue_count()) .. ")"
    elseif page == "settings" then
        return _("Settings")
    elseif page == "advanced_settings" then
        return _("Advanced")
    elseif page == "updates_settings" then
        return _("Updates")
    elseif page == "about_settings" then
        return _("About")
    elseif page == "debug" then
        return _("Debug")
    end
    return _("ZenPM")
end

function Header.draw_actions(view, bb, x, y)
    local s = Theme.scale(42)
    P.box(bb, x, y, s, s, { border = false })
    if not P.image(bb, Images.custom_icon("more_vertical"), x + Theme.scale(8), y + Theme.scale(8),
            s - Theme.scale(16), s - Theme.scale(16), { is_icon = true }) then
        local dot = Theme.scale(6)
        local cx = x + math.floor((s - dot) / 2)
        local first_y = y + math.floor((s - Theme.scale(24)) / 2)
        for i = 0, 2 do
            P.box(bb, cx, first_y + i * Theme.scale(9), dot, dot, {
                border = false,
                background = Theme.ink,
                radius = math.floor(dot / 2),
            })
        end
    end
    local callback = function()
        view.app:show_actions(Geom:new{ x = x, y = y, w = s, h = s })
    end
    P.hit(view, x, y, s, s, callback, "actions")
    focus_control(view, bb, "actions", x, y, s, s, callback)
    return s
end

-- URL for the package-details QR button, or nil when it should be hidden.
function Header.package_qr_url(view)
    local state = view.app.state
    if state.page ~= "package_details" then return nil end
    local url = Models.package_source_url(state.current_package)
    return url and view.app.can_show_qr_code() and url or nil
end

function Header.draw_qr_button(view, bb, x, y, url)
    local s = Theme.scale(42)
    P.box(bb, x, y, s, s, { border = false })
    local inset = Theme.scale(8)
    InlineIcons.paint(bb, "qrcode", x + inset, y + inset, s - 2 * inset, s - 2 * inset)
    local callback = function() view.app:show_qr_code(url) end
    P.hit(view, x, y, s, s, callback, "package-qr")
    focus_control(view, bb, "package-qr", x, y, s, s, callback)
    return s
end

local function icon_button_width(label, icon)
    local label_size = P.text_size(label, Theme.scale(128), "small", { bold = true })
    return Theme.scale(10) + icon + Theme.scale(6) + label_size.w + Theme.scale(14), label_size
end

function Header.draw_sort_button(view, bb, x, y, kind)
    local s = Theme.scale(42)
    local icon = Theme.scale(24)
    local label = _("Sort")
    local w, label_size = icon_button_width(label, icon)
    P.box(bb, x, y, w, s, { border = false, background = Theme.button_bg, radius = math.floor(s / 2) })
    InlineIcons.paint(bb, "sort", x + Theme.scale(10), y, icon, s, { invert = true })
    P.vcenter_text(bb, label, x + Theme.scale(10) + icon + Theme.scale(6), y, label_size.w, s, "small", { bold = true, color = Theme.button_text })
    local callback = function() view.app:prompt_sort(kind) end
    local id = "sort:" .. tostring(kind)
    P.hit(view, x, y, w, s, callback, id, nil, math.floor(s / 2))
    focus_control(view, bb, id, x, y, w, s, callback, true, math.floor(s / 2))
    return w
end

function Header.draw_installed_category_button(view, bb, x, y)
    local h = Theme.scale(42)
    local icon = Theme.scale(24)
    local category = Models.category_for_id(
        view.app.state.filters.installed, view.app.state.show_kindle_scriptlets)
    local label = category and Models.category_label(category) or _("Filter")
    local label_size = P.text_size(label, Theme.scale(128), "small", { bold = true })
    local w = Theme.scale(10) + icon + Theme.scale(6) + label_size.w + Theme.scale(14)
    P.box(bb, x, y, w, h, { border = false, background = Theme.button_bg, radius = math.floor(h / 2) })
    InlineIcons.paint(bb, "filter", x + Theme.scale(10), y, icon, h, { invert = true })
    P.vcenter_text(bb, label, x + Theme.scale(10) + icon + Theme.scale(6), y, label_size.w, h, "small", { bold = true, color = Theme.button_text })
    local callback = function()
        view.app:prompt_installed_category_filter()
    end
    P.hit(view, x, y, w, h, callback, "filter-category:installed", nil, math.floor(h / 2))
    focus_control(view, bb, "filter-category:installed", x, y, w, h, callback, true, math.floor(h / 2))
    return w
end

function Header.draw_back(view, bb, x, y, callback, size, hit_width)
    local s = size or Theme.scale(46)
    P.box(bb, x, y, s, s, { border = false })
    if not P.image(bb, Images.asset("chevron.left.svg"), x + Theme.scale(8), y + Theme.scale(8), s - Theme.scale(16), s - Theme.scale(16), { is_icon = true }) then
        P.center_text(bb, "<", x, y + Theme.scale(13), s, "title", { bold = true })
    end
    P.hit(view, x, y, hit_width or s, s, callback, "back")
    focus_control(view, bb, "back", x, y, hit_width or s, s, callback)
    return s
end

function Header.draw_close(view, bb, x, y)
    local s = Theme.scale(44)
    P.box(bb, x, y, s, s, { border = false })
    if not P.image(bb, Images.asset("close.svg"), x + Theme.scale(6), y + Theme.scale(6), s - Theme.scale(12), s - Theme.scale(12), { is_icon = true }) then
        P.center_text(bb, "×", x, y + Theme.scale(10), s, "title", { bold = true })
    end
    local callback = function() view.app:close_settings() end
    P.hit(view, x, y, s, s, callback, "close-settings")
    focus_control(view, bb, "close-settings", x, y, s, s, callback)
    return s
end

function Header.draw_search_button(view, bb, x, y, kind)
    local s = Theme.scale(42)
    local icon = Theme.scale(24)
    local label = _("Search")
    local w, label_size = icon_button_width(label, icon)
    P.box(bb, x, y, w, s, { border = false, background = Theme.button_bg, radius = math.floor(s / 2) })
    InlineIcons.paint(bb, "search", x + Theme.scale(10), y, icon, s, { invert = true })
    P.vcenter_text(bb, label, x + Theme.scale(10) + icon + Theme.scale(6), y, label_size.w, s, "small", { bold = true, color = Theme.button_text })
    local callback = function() view.app:prompt_filter(kind) end
    local id = "search:" .. kind
    P.hit(view, x, y, w, s, callback, id, nil, math.floor(s / 2))
    focus_control(view, bb, id, x, y, w, s, callback, true, math.floor(s / 2))
    return w
end

local function toolbar_y(y, h, control_h)
    return y + math.floor((h - control_h) / 2)
end

local function title_button_width(label)
    return P.text_size(label, Theme.scale(256), "small", { bold = true }).w + Theme.scale(28)
end

local function draw_title_button(view, bb, x, y, label, callback, hit_id, enabled)
    local h = Theme.scale(42)
    local w = title_button_width(label)
    P.box(bb, x, y, w, h, {
        border_color = enabled and Theme.button_bg or Theme.soft,
        background = enabled and Theme.button_bg or Theme.bg,
        radius = math.floor(h / 2),
    })
    P.center_text_box(bb, label, x, y, w, h, "small", { bold = true, color = enabled and Theme.button_text or Theme.muted })
    if enabled then
        P.hit(view, x, y, w, h, callback, hit_id, nil, math.floor(h / 2))
        focus_control(view, bb, hit_id, x, y, w, h, callback, true, math.floor(h / 2))
    end
    return w
end

local function page_back_callback(view, page)
    if page == "installed" and view.app.state.installed_folder then
        return function() view.app:close_installed_folder() end
    elseif page == "category_details" or page == "readerbackdrop_groups" then
        return function() view.app:go_back() end
    elseif page == "source_details" then
        return function() view.app:show_sources() end
    elseif page == "package_details" then
        return function() view.app:go_back_from_details() end
    elseif page == "queue" then
        return function() view.app:close_queue() end
    elseif page == "advanced_settings" or page == "updates_settings" or page == "about_settings" then
        return function() view.app:show_settings() end
    end
end

local function draw_queue_clear_button(view, bb, x, y)
    local h = Theme.scale(42)
    local icon = h - Theme.scale(14)
    local label = _("Clear")
    local label_size = P.text_size(label, Theme.scale(128), "small", { bold = true })
    local w = Theme.scale(14) + icon + Theme.scale(6) + label_size.w + Theme.scale(14)
    local enabled = view.app:queue_count() > 0 and not view.app.state.queue_running
    P.box(bb, x, y, w, h, {
        background = enabled and Theme.button_bg or Theme.bg,
        border_color = enabled and Theme.button_bg or Theme.soft,
        radius = math.floor(h / 2),
    })
    InlineIcons.paint(bb, "clear", x + Theme.scale(7), y, icon, h, { invert = enabled, dim = not enabled })
    P.vcenter_text(bb, label, x + Theme.scale(7) + icon + Theme.scale(6), y, label_size.w, h, "small", { bold = true, color = enabled and Theme.button_text or Theme.muted })
    if enabled then
        local callback = function() view.app:confirm_clear_queue() end
        P.hit(view, x, y, w, h, callback, "clear-queue", nil, math.floor(h / 2))
        focus_control(view, bb, "clear-queue", x, y, w, h, callback, true, math.floor(h / 2))
    end
end

local function draw_title_bar(view, bb, x, y, w)
    local m = Theme.metrics()
    local page = view.app.state.page
    local settings_page = page == "settings" or page == "advanced_settings"
        or page == "updates_settings" or page == "about_settings"
    local h = settings_page and Theme.scale(58) or m.titlebar_h
    local pad = m.pad
    local title_x = x + pad
    local title_right = x + w - pad
    local top_right_control_x
    local settings_left = Theme.scale(25)
    local settings_leading_w = Theme.scale(62)
    local settings_title_gap = Theme.scale(5)
    if settings_page then title_x = x + settings_left end
    P.box(bb, x, y, w, h, { border = false, background = Theme.panel })
    local back_callback = page_back_callback(view, page)
    if back_callback then
        if settings_page then
            title_x = title_x + settings_leading_w + settings_title_gap
        else
            title_x = title_x + Theme.scale(46) + Theme.scale(6)
        end
    end
    if settings_page then
        local close_s = Theme.scale(44)
        local close_x = title_right - close_s
        Header.draw_close(view, bb, close_x, toolbar_y(y, h, close_s))
        top_right_control_x = close_x
        title_right = close_x - Theme.scale(8)
    else
        local action_s = Theme.scale(42)
        local action_x = title_right - action_s
        Header.draw_actions(view, bb, action_x, toolbar_y(y, h, action_s))
        top_right_control_x = action_x
        local qr_url = Header.package_qr_url(view)
        if qr_url then
            local qr_x = action_x - Theme.scale(4) - action_s
            Header.draw_qr_button(view, bb, qr_x, toolbar_y(y, h, action_s), qr_url)
            top_right_control_x = qr_x
        end
        title_right = top_right_control_x - Theme.scale(8)
    end
    if page == "settings" then
        local logo = Theme.scale(32)
        local logo_x = title_x + math.floor((settings_leading_w - logo) / 2)
        if not P.image(bb, Images.asset("zenpm.svg"), logo_x,
                toolbar_y(y, h, logo), logo, logo, { is_icon = true }) then
            P.center_text_box(bb, "Z", logo_x, toolbar_y(y, h, logo),
                logo, logo, "title", { bold = true })
        end
        title_x = title_x + settings_leading_w + settings_title_gap
        P.vcenter_text(bb, ellipsize(Header.page_title(view), 60), title_x, y,
            math.max(0, title_right - title_x), h, "heading", { bold = true })
    elseif page == "home" then
        local logo = Theme.scale(52)
        if not P.image(bb, Images.asset("zenpm.svg"), title_x, toolbar_y(y, h, logo), logo, logo, { is_icon = true }) then
            P.center_text_box(bb, "Z", title_x, toolbar_y(y, h, logo), logo, logo, "title", { bold = true })
        end
        title_x = title_x + logo + Theme.scale(14)
        P.vcenter_text(bb, _("Welcome") .. " " .. _("to") .. " " .. _("ZenPM"), title_x, y, math.max(0, title_right - title_x), h, "title", { bold = true })
    else
        local title_size = P.vcenter_text(bb, ellipsize(Header.page_title(view), 60), title_x, y, math.max(0, title_right - title_x), h, "heading", { bold = true })
        if back_callback then
            local back_size = Theme.scale(settings_page and 44 or 46)
            local back_x = settings_page
                and x + settings_left + math.floor((settings_leading_w - back_size) / 2) or x + pad
            local back_w = title_x - back_x
                + math.min(math.max(0, title_right - title_x), title_size.w + Theme.scale(8))
            Header.draw_back(view, bb, back_x, toolbar_y(y, h, back_size),
                back_callback, back_size, back_w)
        end
    end
    if settings_page then
        local divider_h = math.max(1, Theme.scale(2))
        P.rect(bb, x, y + h - divider_h, w, divider_h, Theme.soft)
    end
    -- Taps near ZenPM's top-right control should not leak through to
    -- KOReader's title-bar menu gesture. Keep a generous guard on its left
    -- and extend it to the screen edge on its right.
    local guard_x = math.max(x, top_right_control_x - Theme.scale(18))
    view.koreader_menu_tap_guard = { x = guard_x, y = y, w = x + w - guard_x, h = h }
    return y + h
end

function Header.draw(view, bb, x, y, w)
    local page = view.app.state.page
    local m = Theme.metrics()
    local pad = m.pad
    y = draw_title_bar(view, bb, x, y, w)
    local toolbar_h = m.toolbar_h

    local button_y = toolbar_y(y, toolbar_h, Theme.scale(42))
    local control_x = x + pad
    local gap = Theme.scale(6)
    local filter_kind = ({
        search = "search",
        category_details = "category",
        source_details = "source",
        readerbackdrop_groups = "readerbackdrop",
    })[page]
    local sort_kind = ({
        search = "search",
        category_details = "category",
        readerbackdrop_groups = ((view.app.state.readerbackdrop or {}).groups or {}).kind == "tags" and "readerbackdrop"
            or "readerbackdrop_collections",
        installed = view.app.state.installed_folder and "installed_images" or "installed",
        sources = "sources",
        source_details = "source",
    })[page]
    if sort_kind then
        control_x = control_x + Header.draw_sort_button(view, bb, control_x, button_y, sort_kind) + gap
    end
    if page == "installed" and not view.app.state.installed_folder then
        control_x = control_x + Header.draw_installed_category_button(view, bb, control_x, button_y) + gap
    end
    local right_x = x + w - pad
    if page == "sources" then
        local label = "+ " .. _("Add Source")
        right_x = right_x - title_button_width(label)
        draw_title_button(view, bb, right_x, button_y, label, function()
            view.app:prompt_add_source()
        end, "add-source", true)
    elseif page == "installed" then
        local updates = view.app:installed_update_count()
        local label = _("Update All") .. " (" .. tostring(updates) .. ")"
        -- While the queue runs, the updates join it.
        local enabled = updates > 0
        right_x = right_x - title_button_width(label)
        draw_title_button(view, bb, right_x, button_y, label, function()
            view.app:queue_all_updates()
        end, "upgrade-all", enabled)
    end
    if filter_kind then
        local search_w = icon_button_width(_("Search"), Theme.scale(24))
        right_x = right_x - search_w
        Header.draw_search_button(view, bb, right_x, button_y, filter_kind)
    end
    if page == "category_details" and view.app.state.current_category
            and view.app.state.current_category.id == "screensavers"
            and (view.app.state.readerbackdrop or {}).enabled then
        local label = _("Collections")
        right_x = right_x - title_button_width(label) - gap
        draw_title_button(view, bb, right_x, button_y, label, function()
            view.app:show_readerbackdrop_groups("collections")
        end, "readerbackdrop-collections", true)
    end
    if page == "category_details" and view.app.state.current_category
            and view.app.state.current_category.id == "screensavers"
            and (view.app.state.readerbackdrop or {}).enabled then
        local label = _("Tags")
        local button_w = title_button_width(label)
        right_x = right_x - button_w - gap
        draw_title_button(view, bb, right_x, button_y, label, function()
            view.app:show_readerbackdrop_groups("tags")
        end, "readerbackdrop-categories", true)
    end
    if page == "queue" then
        local button_h = Theme.scale(42)
        local confirm_w = Theme.scale(120)
        local confirm_x = x + w - pad - confirm_w
        local enabled = view.app:queue_count() > 0 and not view.app.state.queue_running
        local row_y = button_y
        draw_queue_clear_button(view, bb, control_x, row_y)
        P.box(bb, confirm_x, row_y, confirm_w, button_h, {
            background = enabled and Theme.button_bg or Theme.bg,
            border_color = enabled and Theme.button_bg or Theme.soft,
            radius = math.floor(button_h / 2),
        })
        P.center_text_box(bb, _("Confirm"), confirm_x, row_y, confirm_w, button_h, "small", { bold = true, color = enabled and Theme.button_text or Theme.muted })
        if enabled then
            local callback = function() view.app:prompt_queue_confirmation() end
            P.hit(view, confirm_x, row_y, confirm_w, button_h, callback, "confirm-queue", nil, math.floor(button_h / 2))
            focus_control(view, bb, "confirm-queue", confirm_x, row_y, confirm_w, button_h, callback, true, math.floor(button_h / 2))
        end
        return y + toolbar_h
    end
    if filter_kind or sort_kind then
        return y + toolbar_h
    end
    return y
end

return Header
