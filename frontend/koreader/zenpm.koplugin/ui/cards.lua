local Models = require("models")
local Constants = require("zenpm_constants")
local I18n = dofile(Constants.PLUGIN_DIR .. "/i18n.lua")
local Images = require("ui/images")
local P = require("ui/primitives")
local Theme = require("ui/theme")
local Util = require("zenpm_util")
local _ = require("gettext")

local Cards = {}

local function ellipsize(value, limit)
    local title = tostring(value or "")
    if title and #title > limit then
        title = title:sub(1, limit)
        title = Util.fixUtf8(title, "") .. "…"
    end
    return title
end

local function verification_icon(verified)
    return Images.asset(verified and "verified.svg" or "unverified.svg")
end

local function draw_verification_icon(bb, verified, x, y, size)
    return P.image(bb, verification_icon(verified), x, y, size, size, { is_icon = true })
end

local function package_has_platform(pkg, platform)
    if type(pkg) ~= "table" or type(pkg.platforms) ~= "table" then
        return false
    end
    platform = tostring(platform or ""):lower()
    for _i, value in ipairs(pkg.platforms) do
        if Util.trim(tostring(value or "")):lower() == platform then
            return true
        end
    end
    return false
end

local function package_stars(pkg)
    local stars = Util.trim(tostring(pkg and pkg.stars or ""))
    if stars == "" then
        return nil
    end
    return stars
end

local function should_show_stars(pkg)
    return package_stars(pkg) ~= nil
        and package_has_platform(pkg, "koreader")
end

local function package_author_text(pkg)
    return Util.trim(I18n.dynamic_or(pkg and pkg.author, ""))
end

local function is_zenpm_package(pkg)
    if type(pkg) ~= "table" then return false end
    local module = Util.trim(tostring(pkg.plugin_module or "")):lower()
    local id = Util.trim(tostring(pkg.id or "")):lower()
    return module == "zenpm" or id == "zenpm" or id == "zenpm-koreader"
end

local function queued_action(view, pkg)
    local id = pkg and (pkg.id or pkg.name)
    if not id then return nil end
    local asset = pkg.patch_asset or pkg.icon_pack_asset
    if not asset and Models.is_icon_pack_package(pkg) then
        local assets = Models.package_assets(pkg)
        if #assets == 1 then asset = assets[1].asset end
    end
    local key = tostring(id) .. "\0" .. tostring(asset or "")
    for _i, entry in ipairs(view.app.state.queue or {}) do
        local self_update = entry.self_update or entry.self_reinstall
        if (self_update and is_zenpm_package(pkg)) or entry.key == key then
            return entry.action
        end
    end
end

local function queued_action_icon(action)
    if action == "uninstall" then return "uninstall.svg" end
    if action == "reinstall" then return "reinstall.svg" end
    if action == "install" then return "download.svg" end
    if action == "downgrade" then return "downgrade.svg" end
    return "upgrade.svg"
end

local function package_version_repo_text(pkg, meta_suffix)
    local parts = {}
    local version = pkg and pkg.version
    if pkg and pkg.repo == Constants.REPO_READERBACKDROP_NAME then
        version = nil
    elseif pkg and pkg.installed and pkg.installed_version and pkg.installed_version ~= "" then
        version = pkg.installed_version
    end
    if version and version ~= "" and version ~= "0.0.0" then
        local v = tostring(version):gsub("^[vV]", "")
        table.insert(parts, v:lower() == "source" and v or "v" .. v)
    end
    table.insert(parts, meta_suffix and meta_suffix ~= "" and meta_suffix
        or pkg and pkg.category == "screensavers" and _("Screensaver")
        or pkg and pkg.category == "wallpapers" and _("Wallpaper")
        or Models.repo_display_name(I18n.dynamic_or(pkg and pkg.repo, "?")))
    if pkg and pkg.repo == Constants.REPO_READERBACKDROP_NAME then
        local transparent = Images.is_transparent(Images.package_icon(pkg))
        if transparent ~= nil then
            table.insert(parts, transparent and _("Transparent") or _("Opaque"))
        end
    end
    return table.concat(parts, " • ")
end

local function action_pill(view, bb, text, x, y, w, h, callback, icon, icon_size, invert_icon, focus)
    P.box(bb, x, y, w, h, { background = Theme.button_bg, border_size = 2, border_color = Theme.button_bg, radius = math.floor(h / 2) })
    if icon then
        icon_size = icon_size or Theme.font_scale(18)
        local gap = Theme.font_scale(4)
        local text_size = P.text_size(text, w - icon_size - gap, "small", { bold = true })
        local content_w = icon_size + gap + text_size.w
        local content_x = x + math.max(0, math.floor((w - content_w) / 2))
        local icon_y = y + math.max(0, math.floor((h - icon_size) / 2))
        if not P.image(bb, icon, content_x, icon_y, icon_size, icon_size, { is_icon = true, invert = invert_icon }) then
            P.center_text_box(bb, "↓", content_x, icon_y, icon_size, icon_size, "small", { bold = true, color = Theme.button_text })
        end
        P.text(bb, text, content_x + icon_size + gap, y + math.max(0, math.floor((h - text_size.h) / 2)), text_size.w, "small", { bold = true, color = Theme.button_text })
    else
        P.center_text_box(bb, text, x, y, w, h, "small", { bold = true, color = Theme.button_text })
    end
    P.hit(view, x, y, w, h, callback, text, nil, math.floor(h / 2))
    if focus then
        focus.inverse = true
        focus.radius = math.floor(h / 2)
        P.focus_control(view, bb, focus.id, x, y, w, h, callback, focus)
    end
end

local function package_icon_zoom(value, source)
    if source ~= "package" then
        return 1
    end
    value = tostring(value or ""):lower()
    if value:find("favicon", 1, true) or value:match("%.ico[%?%#]?$") then
        return 1.75
    end
    return 1
end

function Cards.package(view, bb, pkg, x, y, w, opts)
    opts = opts or {}
    local m = Theme.metrics()
    local h = opts.height or m.card_h
    P.box(bb, x, y, w, h, { border = opts.border })
    local pad = opts.pad or Theme.scale(10)
    local is_image_asset = Models.is_image_asset_package(pkg)
    local icon_file, icon_is_icon, icon_value, icon_source
    if not opts.compact then
        icon_file, icon_is_icon, icon_value, icon_source = view.app:package_icon_file(pkg)
    end
    local icon_w = opts.compact and 0 or math.min(opts.icon_w
        or (is_image_asset and icon_source == "package" and h - pad * 2 or Theme.scale(64)), h - pad * 2)
    local text_x = x + pad + icon_w + (icon_w > 0 and Theme.scale(14) or 0)
    local queued = queued_action(view, pkg)
    local action_text = queued and _("Queued") or Models.package_action_label(pkg)
    local update_action = not queued and pkg.installed and pkg.update_available and not pkg.update_ignored
    local action_icon = queued and Images.asset(queued_action_icon(queued))
        or (update_action and Images.asset("upgrade.svg") or nil)
    local action_text_size = P.text_size(action_text, Theme.scale(256), "small", { bold = true })
    local action_w = math.max(opts.action_w or m.action_w, action_text_size.w + Theme.scale(24))
    local action_icon_size = (queued or update_action) and Theme.font_scale(24) or Theme.font_scale(18)
    if action_icon then
        action_w = action_w + action_icon_size + Theme.font_scale(4)
    end
    local action_h = math.max(opts.action_h or m.action_h, action_text_size.h + Theme.scale(10))
    if action_icon then
        action_h = math.max(action_h, action_icon_size + Theme.scale(10))
    end
    local action_x = x + w - action_w - pad
    local action_y = y + math.floor((h - action_h) / 2)
    local status_icon_size = (pkg.installed or should_show_stars(pkg)) and Theme.font_scale(28) or 0
    if status_icon_size > 0 then
        action_y = math.min(
            y + h - action_h - pad,
            math.max(action_y, y + Theme.scale(5) + status_icon_size + Theme.scale(6))
        )
    end
    local text_w = action_x - text_x - Theme.scale(8)
    local disabled = pkg.installed and view.app:package_disabled(pkg)
    local ink = disabled and Theme.muted or nil
    local id = tostring(pkg.id or pkg.name or "")
    local asset = tostring(pkg.patch_asset or pkg.icon_pack_asset or "")
    local focus_key = "package:" .. id .. ":" .. asset
    local action_focus_key = "package-action:" .. id .. ":" .. asset
    local function show_details()
        local details_tab = (view.app.state.page == "installed" or view.app.state.page == "search")
            and pkg.installed and pkg.update_available and not pkg.update_ignored and "release_notes" or nil
        view.app:show_package_details(pkg.id or pkg.name, view.app.state.active_tab, false, details_tab, pkg.patch_asset or pkg.icon_pack_asset)
    end

    if icon_w > 0 then
        local ix = x + pad
        local iy = y + math.floor((h - icon_w) / 2)
        local zoom = is_image_asset and icon_source == "package" and 1.1 or package_icon_zoom(icon_value, icon_source)
        local painted = zoom > 1 and P.image_zoomed(bb, icon_file, ix, iy, icon_w, icon_w, zoom, { is_icon = icon_is_icon })
            or P.image(bb, icon_file, ix, iy, icon_w, icon_w, { is_icon = icon_is_icon })
        if not painted then
            P.center_text_box(bb, pkg.repo == "KindleForge" and "KF" or "Z", ix, iy, icon_w, icon_w, "small", { bold = true, color = ink })
        end
        if disabled then
            P.dim(bb, ix, iy, icon_w, icon_w)
        end
    end

    local title = ellipsize(Models.package_display_name(pkg, _("Unknown package")), 60)
    local description = ellipsize(opts.second_line or I18n.dynamic_or(pkg.description, _("No description")), 56)
    -- When a caller overrides second_line (e.g. details "By <author>"), skip the separate author row.
    local author = opts.second_line and "" or ellipsize(package_author_text(pkg), 56)
    local meta_text = ellipsize(package_version_repo_text(pkg, opts.meta_suffix), 56)
    local body_role = opts.body_role or "tiny"
    local title_role = opts.title_role or "card_title"
    -- Vertical text padding kept tighter than the horizontal pad so 4 rows fit.
    local vpad = opts.vpad or Theme.scale(5)
    local title_y = y + vpad
    local max_bottom = y + h - vpad
    -- Reserve meta-row room only when it includes the verification badge.
    local verify_size = Theme.font_scale(20)
    local verify_gap = Theme.font_scale(5)
    local show_verification = not is_image_asset
    local meta_w = show_verification and text_w - verify_size - verify_gap or text_w

    local rows = {}
    if opts.show_title ~= false then
        table.insert(rows, { text = title, w = text_w, role = title_role, bold = true })
    end
    if author ~= "" then
        table.insert(rows, { text = author, w = text_w, role = body_role })
    end
    table.insert(rows, { text = description, w = text_w, role = body_role })
    table.insert(rows, { text = meta_text, w = meta_w, role = body_role, meta = true })
    for _i, row in ipairs(rows) do
        row.size = P.text_size(row.text, row.w, row.role, { bold = row.bold })
    end

    -- Equal gap between rows, capped small so lines sit tight, then clamped to
    -- the slack so the last row's bottom can never spill past the card border.
    local total_text_h = 0
    for _i, row in ipairs(rows) do
        total_text_h = total_text_h + row.size.h
    end
    -- Hide only the author when its rendered rows would overlap.
    if author ~= "" and total_text_h > max_bottom - title_y then
        table.remove(rows, 2)
        total_text_h = 0
        for _i, row in ipairs(rows) do
            total_text_h = total_text_h + row.size.h
        end
    end
    local slack = (max_bottom - title_y) - total_text_h
    local gap = opts.text_gap or Theme.scale(4)
    if #rows > 1 then
        gap = math.max(0, math.min(gap, math.floor(slack / (#rows - 1))))
    end

    -- Center the whole text block vertically, matching the icon's centering.
    local block_h = total_text_h + gap * (#rows - 1)
    local cursor = y + math.floor((h - block_h) / 2)
    cursor = math.max(cursor, title_y)
    for _i, row in ipairs(rows) do
        row.y = cursor
        cursor = cursor + row.size.h + gap
    end
    -- Hard clamp: pull rows up if the last would overrun the card bottom.
    local last = rows[#rows]
    local overrun = (last.y + last.size.h) - max_bottom
    if overrun > 0 then
        for _i, row in ipairs(rows) do
            row.y = row.y - overrun
        end
    end

    for _i, row in ipairs(rows) do
        P.text(bb, row.text, text_x, row.y, row.w, row.role, { bold = row.bold, color = ink })
    end
    local meta_row = rows[#rows]
    if show_verification then
        local verify_x = text_x + math.min(meta_row.size.w + verify_gap, text_w - verify_size)
        local verify_y = meta_row.y + math.floor((meta_row.size.h - verify_size) / 2)
        draw_verification_icon(bb, Models.package_verified(pkg), verify_x, verify_y, verify_size)
        if disabled then
            P.dim(bb, verify_x, verify_y, verify_size, verify_size)
        end
    end

    local metric_right_x = x + w - Theme.scale(6)
    if pkg.installed then
        local check = Theme.font_scale(20)
        local gap = Theme.scale(12)
        local status_w = check + (pkg.update_ignored and check + gap or 0)
        local status_x = x + w - status_w - Theme.scale(6)
        metric_right_x = status_x - gap
        local status_y = y + Theme.scale(5)
        local check_x = status_x + status_w - check
        if pkg.update_ignored then
            P.image(bb, Images.asset("sync_off.svg"), status_x, status_y, check, check, { is_icon = true })
        end
        if not P.image(bb, Images.asset("checkmark.svg"), check_x, status_y, check, check, { is_icon = true }) then
            P.center_text(bb, "v", check_x, status_y + Theme.scale(2), check, "small", { bold = true, color = ink })
        end
        if disabled then
            P.dim(bb, check_x, status_y, check, check)
            if pkg.update_ignored then
                P.dim(bb, status_x, status_y, check, check)
            end
        end
    end
    if should_show_stars(pkg) then
        local star = Theme.font_scale(20)
        local sx = metric_right_x - star
        local sy = y + Theme.scale(5)
        local stars = package_stars(pkg)
        local gap = Theme.font_scale(4)
        local number_size = P.text_size(stars, Theme.scale(72), "small", { bold = true })
        P.text(bb, stars, sx - number_size.w - gap, sy + math.floor((star - number_size.h) / 2), Theme.scale(72), "small", { bold = true, color = ink })
        local readerbackdrop = pkg.repo == Constants.REPO_READERBACKDROP_NAME
        if not P.image(bb, Images.asset(readerbackdrop and "downloads.svg" or "star.filled.svg"), sx, sy, star, star, { is_icon = true }) then
            P.center_text(bb, readerbackdrop and "↓" or "*", sx, sy + Theme.scale(2), star, "small", { bold = true })
        end
        if disabled then
            P.dim(bb, sx, sy, star, star)
        end
    end

    local focus_box = opts.focus_box or { x = x, y = y, w = w, h = h }
    P.hit(view, focus_box.x, focus_box.y, focus_box.w, focus_box.h, show_details, focus_key)
    action_pill(view, bb, action_text, action_x, action_y, action_w, action_h, function()
        view.app:perform_package_action(pkg, function()
            view.app:reload_current_page()
        end)
    end, action_icon, action_icon_size, queued ~= nil or update_action, {
        id = action_focus_key,
        focus_type = "package_action",
        focus_column = "action",
        focus_content = true,
        list_group = opts.focus_group,
        list_index = opts.focus_index,
        list_count = opts.focus_count,
    })
    if P.focus_target(view, focus_key, focus_box.x, focus_box.y, focus_box.w, focus_box.h, show_details, {
        focus_type = "package",
        focus_column = "main",
        focus_content = true,
        focus_primary = true,
        list_group = opts.focus_group,
        list_index = opts.focus_index,
        list_count = opts.focus_count,
    }) then
        P.focus_outline(bb, focus_box.x, focus_box.y, focus_box.w, focus_box.h)
    end
    return h
end

function Cards.featured(view, bb, pkg, x, y, w, opts)
    opts = opts or {}
    local m = Theme.metrics()
    local h = opts.height or m.featured_h
    P.box(bb, x, y, w, h)
    local art_h = h - Theme.scale(150)
    local border = Theme.scale(2)
    if not P.image_zoomed_masked(bb, view.app:package_featured_file(pkg), x + border, y + border, w - border * 2, art_h - border, 1.1, {
        is_icon = false,
        outer_bounds = { x = x, y = y, w = w, h = h },
        mask_bounds = { x = x + border, y = y + border, w = w - border * 2, h = h - border * 2 },
    }) then
        P.center_text(bb, _("Featured"), x, y + math.floor(art_h / 2) - Theme.scale(14), w, "heading", { bold = true, color = Theme.muted })
    end
    P.rect(bb, x, y + art_h - Theme.scale(1), w, Theme.scale(1), Theme.border)
    Cards.package(view, bb, pkg, x + Theme.scale(2), y + art_h, w - Theme.scale(4), {
        compact = true,
        height = h - art_h - Theme.scale(3),
        pad = Theme.scale(6),
        text_gap = Theme.scale(1),
        body_role = "tiny_lg",
        action_w = Theme.scale(104),
        action_h = Theme.scale(42),
        border = false,
        focus_box = { x = x, y = y, w = w, h = h },
        focus_group = opts.focus_group,
        focus_index = opts.focus_index,
        focus_count = opts.focus_count,
    })
    return h
end

function Cards.source(view, bb, repo, x, y, w, opts)
    opts = opts or {}
    local m = Theme.metrics()
    local h = opts.height or m.repo_h
    P.box(bb, x, y, w, h)
    local pad = Theme.scale(10)
    local icon = Theme.scale(62)
    local ix = x + pad
    local iy = y + math.floor((h - icon) / 2)
    if not P.image(bb, view.app:repo_icon_file(repo), ix, iy, icon, icon, { is_icon = true }) then
        P.center_text(bb, repo.name == "KindleForge" and "KF" or "SRC", ix, iy + Theme.scale(18), icon, "small", { bold = true })
    end

    local action_w = repo.default and 0 or Theme.scale(96)
    local text_x = x + pad + icon + Theme.scale(10)
    local text_w = w - (text_x - x) - pad - action_w - (action_w > 0 and Theme.scale(12) or 0)
    local title_y = y + Theme.scale(24)
    local url_y = y + Theme.scale(66)
    local verify_size = Theme.font_scale(18)
    local verify_gap = Theme.font_scale(5)
    local show_verification = repo.name ~= Constants.REPO_READERBACKDROP_NAME
    local title_w = show_verification and text_w - verify_size - verify_gap or text_w
    local title_size = P.text(bb, ellipsize(Models.repo_display_name(I18n.dynamic_or(repo.name, _("Source"))), 60), text_x, title_y, title_w, "heading", { bold = true })
    if show_verification then
        draw_verification_icon(bb, Models.repo_verified(repo), text_x + math.min(title_size.w + verify_gap, text_w - verify_size), title_y + math.floor((title_size.h - verify_size) / 2), verify_size)
    end
    P.text(bb, ellipsize(repo.url or "", 54), text_x, url_y, text_w, "small")

    local id = tostring(repo.name or "")
    local source_key = "source:" .. id
    local remove_key = "source-action:" .. id
    local function show_details()
        view.app:show_source_details(repo.name)
    end
    if action_w > 0 then
        action_pill(view, bb, _("Remove"), x + w - action_w - pad, y + math.floor((h - m.action_h) / 2), action_w, m.action_h, function()
            view.app:confirm_remove_source(repo.name)
        end, nil, nil, nil, {
            id = remove_key,
            focus_type = "source_action",
            focus_column = "action",
            focus_content = true,
            list_group = opts.focus_group,
            list_index = opts.focus_index,
            list_count = opts.focus_count,
        })
    end
    P.hit(view, x, y, w - action_w - pad, h, show_details, source_key)
    P.focus_control(view, bb, source_key, x, y, w, h, show_details, {
        focus_type = "source",
        focus_column = "main",
        focus_content = true,
        focus_primary = true,
        list_group = opts.focus_group,
        list_index = opts.focus_index,
        list_count = opts.focus_count,
    })
    return h
end

function Cards.compact(view, bb, x, y, w, opts)
    opts = opts or {}
    local m = Theme.metrics()
    local h = opts.height or m.category_h
    P.box(bb, x, y, w, h, { border = opts.border, radius = opts.radius })
    if opts.divider or opts.top_divider then
        local divider_h = math.max(1, Theme.scale(1))
        if opts.top_divider then P.rect(bb, x, y, w, divider_h, Theme.soft) end
        if opts.divider then P.rect(bb, x, y + h - divider_h, w, divider_h, Theme.soft) end
    end
    local pad = Theme.scale(10)
    local icon = math.min(Theme.scale(52), math.max(Theme.scale(32), h - Theme.scale(16)))
    local ix = x + pad
    local iy = y + math.floor((h - icon) / 2)
    if not P.image(bb, opts.icon, ix, iy, icon, icon, { is_icon = true }) then
        P.center_text(bb, opts.icon_fallback or "?", ix, iy + Theme.scale(14), icon, "small", { bold = true, color = opts.title_color })
    end
    if opts.dim_icon then P.dim(bb, ix, iy, icon, icon) end

    local text_x = x + pad + icon + Theme.scale(12)
    local right_icon = opts.right_icon and math.min(Theme.scale(30), h - Theme.scale(16)) or 0
    local text_w = w - (text_x - x) - pad - right_icon - (right_icon > 0 and Theme.scale(12) or 0)
    local compact = h < m.category_h
    local title_role = opts.title_role or (compact and "card_title" or "heading")
    local subtitle_role = opts.subtitle_role or (compact and "tiny" or "small")
    local title_opts = { bold = true, color = opts.title_color, padding = opts.text_padding }
    local subtitle_opts = { color = opts.subtitle_color, padding = opts.text_padding }
    local title_size = P.text_size(opts.title or "", text_w, title_role, title_opts)
    local sub_size = P.text_size(opts.subtitle or "", text_w, subtitle_role, subtitle_opts)
    local gap = opts.subtitle_gap or Theme.scale(1)
    local has_subtitle = opts.subtitle and opts.subtitle ~= ""
    local stack_h = title_size.h + (has_subtitle and sub_size.h + gap or 0)
    local title_y = iy + math.floor((icon - stack_h) / 2) + (opts.text_offset_y or 0)
    local subtitle_y = title_y + title_size.h + gap
    P.text(bb, opts.title or "", text_x, title_y, text_w, title_role, title_opts)
    P.text(bb, opts.subtitle or "", text_x, subtitle_y, text_w, subtitle_role, subtitle_opts)
    if right_icon > 0 then
        local icon_x = x + w - pad - right_icon
        P.image(bb, opts.right_icon, icon_x, y + math.floor((h - right_icon) / 2), right_icon, right_icon, { is_icon = true })
    end

    P.hit(view, x, y, w, h, opts.callback, opts.hit_id)
    if opts.focus then
        P.focus_control(view, bb, opts.focus.id, x, y, w, h, opts.callback, opts.focus)
    end
    return h
end

function Cards.category(view, bb, category, x, y, w, opts)
    opts = opts or {}
    local unavailable = Models.image_category_unavailable(category.id)
    local empty_image_category = category.count == 0
        and (category.id == "screensavers" or category.id == "wallpapers")
    local subtitle = tostring(category.count_label or category.count or 0) .. " " .. _("packages")
    if unavailable then
        subtitle = _("Temporarily unavailable")
    elseif empty_image_category then
        subtitle = ""
    end
    return Cards.compact(view, bb, x, y, w, {
        height = opts.height,
        icon = Images.asset(category.icon or "packages.svg"),
        icon_fallback = tostring(category.label or "?"):sub(1, 1),
        dim_icon = unavailable,
        title = I18n.dynamic_or(category.label, _("Category")),
        title_color = unavailable and Theme.muted or nil,
        subtitle = subtitle,
        subtitle_color = unavailable and Theme.muted or nil,
        subtitle_gap = 0,
        text_padding = 0,
        border = false,
        radius = false,
        divider = true,
        top_divider = opts.top_divider,
        callback = function() view.app:open_category(category.id) end,
        hit_id = "category:" .. tostring(category.id),
        focus = opts.focus,
    })
end

return Cards
