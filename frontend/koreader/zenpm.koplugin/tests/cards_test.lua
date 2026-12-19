local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. root .. "/ui/?.lua;" .. package.path

local painted_text = {}
local painted_text_x = {}
local painted_text_y = {}
local painted_text_opts = {}
local painted_images = {}
local painted_boxes = {}
local painted_rects = {}
local painted_dims = {}
local hit_callbacks = {}
local hit_boxes = {}
local hit_order = {}
local focus_boxes = {}

package.preload["zenpm_constants"] = function()
    return { PLUGIN_DIR = root, REPO_READERBACKDROP_NAME = "ReaderBackdrop" }
end
package.preload["i18n"] = function()
    return { dynamic_or = function(value, fallback) return value or fallback end }
end
package.preload["models"] = function()
    local date_models = dofile(root .. "/models.lua")
    return {
        localized_date = date_models.localized_date,
        friendly_published_at = date_models.friendly_published_at,
        is_patch_package = function() return false end,
        is_icon_pack_package = date_models.is_icon_pack_package,
        asset_details_tab = date_models.asset_details_tab,
        patch_file_installed = date_models.patch_file_installed,
        package_action_label = function() return "Update" end,
        package_display_name = function(pkg, fallback) return pkg.name or fallback end,
        package_verified = function() return true end,
        package_assets = date_models.package_assets,
        has_release_notes = function(pkg) return pkg.release_notes ~= nil end,
        is_font_package = function() return false end,
        is_image_asset_package = function(pkg)
            return pkg.category == "wallpapers" or pkg.category == "screensavers"
        end,
        image_category_unavailable = date_models.image_category_unavailable,
        category_for_id = function(id)
            return { id = id, label = id == "wallpapers" and "Wallpapers" or "Screensavers",
                icon = id == "wallpapers" and "wallpaper.svg" or "screensaver.svg" }
        end,
        category_label = function(category) return category.label end,
        filter_packages_by_category = function(packages, id)
            local out = {}
            for _i, pkg in ipairs(packages or {}) do
                if pkg.category == id then table.insert(out, pkg) end
            end
            return out
        end,
        repo_display_name = function(value) return value end,
        package_source_url = date_models.package_source_url,
    }
end
package.preload["ui/images"] = function()
    return {
        asset = function(name) return name end,
        custom_icon = function() return nil end,
        package_icon = function(pkg) return pkg.icon_url end,
        is_transparent = function(value)
            if value == "/packages/readerbackdrop-moonlight/preview" then return true end
            if value == "/packages/readerbackdrop-opaque/preview" then return false end
        end,
    }
end
package.preload["ui/primitives"] = function()
    return {
        box = function(_i, x, y, w, h, opts)
            table.insert(painted_boxes, { x = x, y = y, w = w, h = h, opts = opts })
        end,
        rect = function(_i, x, y, w, h, color)
            table.insert(painted_rects, { x = x, y = y, w = w, h = h, color = color })
        end,
        text = function(_i, text, x, y, _width, _role, opts)
            table.insert(painted_text, text)
            painted_text_x[text] = x
            painted_text_y[text] = y
            painted_text_opts[text] = opts
        end,
        text_size = function(text) return { w = #text, h = 1 } end,
        vcenter_text = function(_i, text) return { w = #text, h = 1 } end,
        image = function(_i, file, x, y, w, h, opts)
            if not file then return false end
            painted_images[file] = { x = x, y = y, w = w, h = h, is_icon = opts and opts.is_icon }
            return true
        end,
        image_zoomed = function(_i, file, _j, _k, w, h, zoom, opts)
            painted_images[file] = { w = w, h = h, zoom = zoom, is_icon = opts and opts.is_icon }
            return true
        end,
        image_zoomed_masked = function() return true end,
        center_text_box = function() end,
        dim = function(_i, x, y, w, h) table.insert(painted_dims, { x = x, y = y, w = w, h = h }) end,
        hit = function(_i, x, y, w, h, callback, id, _allow_flash, radius)
            hit_callbacks[id] = callback
            hit_boxes[id] = { x = x, y = y, w = w, h = h, radius = radius }
            table.insert(hit_order, id)
        end,
        focus_control = function(_i, _j, id, x, y, w, h, callback, opts)
            focus_boxes[id] = { x = x, y = y, w = w, h = h, callback = callback, radius = opts and opts.radius }
        end,
        focus_target = function() return false end,
        focus_outline = function() end,
    }
end
package.preload["ui/scale"] = function()
    return { font_from_px = function(px) return "px:" .. px end }
end
package.preload["ui/theme"] = function()
    return {
        panel = 0,
        border = 0,
        button_bg = 0,
        button_text = 0,
        ink = 0,
        muted = 0,
        soft = 0,
        metrics = function()
            return { card_h = 80, category_h = 84, action_w = 40, action_h = 20, pad = 8, card_gap = 4, touch_min = 20, titlebar_h = 58, toolbar_h = 58 }
        end,
        scale = function(value) return value end,
        font_scale = function(value) return value end,
    }
end
package.preload["zenpm_util"] = function()
    return {
        trim = function(value) return tostring(value):match("^%s*(.-)%s*$") end,
        fixUtf8 = function(value) return value end,
    }
end
local gettext = setmetatable({ translation = {}, context = {} }, {
    __call = function(self, value) return self.translation[value] or value end,
})
package.preload["gettext"] = function() return gettext end

local Cards = require("ui/cards")
Cards.package({
    app = {
        state = {
            active_tab = "installed",
            queue = {
                { action = "update", self_update = true, key = "zenpm\0" },
            },
        },
        package_disabled = function() return false end,
        package_icon_file = function() return "zenpm.svg" end,
        perform_package_action = function() end,
        show_package_details = function() end,
    },
}, {}, {
    id = "zenpm-koreader",
    name = "ZenPM",
    plugin_module = "zenpm",
    installed = true,
    update_available = true,
    version = "1.0.0",
    repo = "ZenLabs",
}, 0, 0, 300, { compact = true })

assert(painted_text[#painted_text] == "Queued")
local package_hit = hit_boxes["package:zenpm-koreader:"]
assert(package_hit.x == 0 and package_hit.y == 0 and package_hit.w == 300 and package_hit.h == 80,
    "package feedback must cover the full row, including the action area")
assert(hit_order[1] == "package:zenpm-koreader:" and hit_order[2] == "Queued",
    "the action button must stay above the full-row hitbox")
assert(package_hit.radius == nil, "rows must keep their existing feedback shape")
assert(hit_boxes.Queued.radius == painted_boxes[#painted_boxes].opts.radius
    and focus_boxes["package-action:zenpm-koreader:"].radius == painted_boxes[#painted_boxes].opts.radius,
    "action feedback must match the pill for touch and D-pad presses")

do
    hit_order = {}
    local opened_details, action_package, reloaded
    local pkg = { id = "featured-reader", name = "Featured Reader" }
    Cards.featured({
        app = {
            state = { page = "home", active_tab = "home", queue = {} },
            package_featured_file = function() return "featured.jpg" end,
            show_package_details = function(_i, ...) opened_details = { ... } end,
            perform_package_action = function(_i, selected, callback)
                action_package = selected
                callback()
            end,
            reload_current_page = function() reloaded = true end,
        },
    }, {}, pkg, 10, 20, 300, { height = 304 })

    local featured_hit = hit_boxes["package:featured-reader:"]
    assert(featured_hit.x == 10 and featured_hit.y == 20 and featured_hit.w == 300 and featured_hit.h == 304,
        "featured feedback must cover the artwork and full row, including the action area")
    assert(#hit_order == 2 and hit_order[1] == "package:featured-reader:" and hit_order[2] == "Update",
        "the action button must stay above a single full-card hitbox")
    local action_hit = hit_boxes.Update
    assert(action_hit.x > featured_hit.x and action_hit.y > featured_hit.y
        and action_hit.x + action_hit.w < featured_hit.x + featured_hit.w
        and action_hit.y + action_hit.h < featured_hit.y + featured_hit.h)
    hit_callbacks["package:featured-reader:"]()
    assert(opened_details[1] == pkg.id and opened_details[2] == "home" and opened_details[4] == nil)
    hit_callbacks.Update()
    assert(action_package == pkg and reloaded, "the featured action button must still perform its package action")
end

painted_text = {}
Cards.package({
    app = {
        state = { active_tab = "installed", queue = {} },
        package_disabled = function() return false end,
        package_icon_file = function() return "wallpaper.jpg", false, "wallpaper.jpg", "package" end,
        perform_package_action = function() end,
        show_package_details = function() end,
    },
}, {}, {
    id = "wallpaper",
    name = "Wallpaper",
    category = "wallpapers",
    author = "Zen Labs",
    version = "1.0.0",
    repo = "ZenLabs",
}, 0, 0, 300, { height = 92, show_title = false, second_line = "By Zen Labs" })

for _i, text in ipairs(painted_text) do
    assert(text ~= "Wallpaper")
end
assert(painted_text[1] == "By Zen Labs")
assert(painted_images["wallpaper.jpg"].w == 72 and painted_images["wallpaper.jpg"].h == 72)
assert(painted_images["wallpaper.jpg"].zoom == 1.1)
assert(painted_images["wallpaper.jpg"].is_icon == false)

Cards.package({
    app = {
        state = { active_tab = "installed", queue = {} },
        package_disabled = function() return false end,
        package_icon_file = function() return "wallpaper.svg", true, "wallpaper.svg", "fallback" end,
        show_package_details = function() end,
    },
}, {}, {
    id = "wallpaper-placeholder",
    name = "Wallpaper placeholder",
    category = "wallpapers",
}, 0, 0, 300, { height = 92 })
assert(painted_images["wallpaper.svg"].w == 64 and painted_images["wallpaper.svg"].h == 64)

painted_boxes = {}
painted_rects = {}
painted_text_y = {}
Cards.category({
    app = { show_category_details = function() end },
}, {}, {
    id = "wallpapers",
    label = "Wallpapers",
    icon = "wallpaper.svg",
    count = 2,
    count_label = "2085",
}, 0, 0, 300, { height = 60, top_divider = true })
assert(painted_boxes[1].opts.border == false and painted_boxes[1].opts.radius == false)
assert(#painted_rects == 2 and painted_rects[1].y == 0 and painted_rects[2].y == 59)
assert(painted_text_y["2085 packages"] == painted_text_y.Wallpapers + 1)

do
    local P = require("ui/primitives")
    local text_size = P.text_size
    local line_heights = { card_title = 24, tiny = 20, heading = 30, small = 26 }
    P.text_size = function(text, _width, role, opts)
        local padding = opts and opts.padding or 2
        return { w = #text, h = line_heights[role] + padding * 2 }
    end
    for _i, height in ipairs({ 44, 60, 84, 85 }) do
        Cards.category({ app = { show_category_details = function() end } }, {}, {
            id = "wallpapers", label = "Wallpapers", icon = "wallpaper.svg", count = 2,
        }, 10, 20, 300, { height = height })
        local title_h = line_heights[height < 84 and "card_title" or "heading"]
        local subtitle_h = line_heights[height < 84 and "tiny" or "small"]
        assert(painted_text_y["2 packages"] == painted_text_y.Wallpapers + title_h,
            "category lines must be stacked at their natural line height")
        local icon = painted_images["wallpaper.svg"]
        local text_center = painted_text_y.Wallpapers + (title_h + subtitle_h) / 2
        assert(math.abs(text_center - (icon.y + icon.h / 2)) <= 0.5,
            "the category text block must be vertically centered with its icon")
        assert(painted_text_opts.Wallpapers.padding == 0 and painted_text_opts["2 packages"].padding == 0,
            "category text must be painted with the same padding used to measure it")
    end
    Cards.category({ app = { show_category_details = function() end } }, {}, {
        id = "wallpapers", label = "Wallpapers", icon = "wallpaper.svg", count = 0,
    }, 10, 20, 300, { height = 60 })
    local icon = painted_images["wallpaper.svg"]
    assert(painted_text_y.Wallpapers + line_heights.card_title / 2 == icon.y + icon.h / 2,
        "a category without a count must center the title alone")
    P.text_size = text_size
end

painted_text = {}
Cards.category({
    app = { show_category_details = function() end },
}, {}, {
    id = "wallpapers",
    label = "Wallpapers",
    count = 0,
    count_label = "2085",
}, 0, 0, 300)
assert(painted_text[1] == "Wallpapers" and painted_text[2] == "")
assert(hit_callbacks["category:wallpapers"])

do (function()
    -- While image categories are switched off, their cards are grayed out and say why.
    local Constants = require("zenpm_constants")
    local Theme = require("ui/theme")
    Constants.IMAGE_CATEGORIES_UNAVAILABLE = true
    local opened = {}
    local view = { app = { open_category = function(_i, id) table.insert(opened, id) end } }
    painted_text, painted_dims = {}, {}
    Cards.category(view, {}, {
        id = "screensavers", label = "Screensavers", icon = "screensaver.svg", count = 2085,
    }, 0, 0, 300, { height = 60 })
    assert(painted_text[1] == "Screensavers" and painted_text[2] == "Temporarily unavailable")
    assert(painted_text_opts.Screensavers.color == Theme.muted
        and painted_text_opts["Temporarily unavailable"].color == Theme.muted)
    assert(#painted_dims == 1, "the icon must be dimmed")
    hit_callbacks["category:screensavers"]()
    assert(opened[1] == "screensavers", "tapping still reaches the app, which explains")

    painted_text, painted_dims = {}, {}
    Cards.category(view, {}, { id = "utility", label = "Utility", count = 3 }, 0, 0, 300, { height = 60 })
    assert(painted_text[2] == "3 packages" and painted_text_opts.Utility.color == nil and #painted_dims == 0,
        "other categories are unaffected")
    Constants.IMAGE_CATEGORIES_UNAVAILABLE = nil
end)() end

painted_text = {}
local opened_update_details
Cards.package({
    app = {
        state = { page = "installed", active_tab = "installed", queue = {} },
        package_disabled = function() return false end,
        package_icon_file = function() return "reader.svg" end,
        perform_package_action = function() end,
        show_package_details = function(_i, ...)
            opened_update_details = { ... }
        end,
    },
}, {}, {
    id = "reader",
    name = "Reader",
    installed = true,
    update_available = true,
    version = "1.0.0",
    repo = "ZenLabs",
}, 0, 0, 300, { meta_suffix = "Yesterday" })

hit_callbacks["package:reader:"]()
assert(opened_update_details[1] == "reader")
assert(opened_update_details[2] == "installed")
assert(opened_update_details[3] == false)
assert(opened_update_details[4] == "release_notes")

local found_update_meta = false
for _i, text in ipairs(painted_text) do
    if text == "v1.0.0 • Yesterday" then found_update_meta = true end
    assert(text ~= "v1.0.0 • ZenLabs")
end
assert(found_update_meta)

for _i, page in ipairs({ "search", "installed", "category_details" }) do
    for _j, status in ipairs({ "update", "ignored", "current", "uninstalled" }) do
        painted_text = {}
        Cards.package({
            app = {
                state = { page = page, active_tab = page, queue = {} },
                package_disabled = function() return false end,
                package_icon_file = function() return "reader.svg" end,
                show_package_details = function(_k, ...)
                    opened_update_details = { ... }
                end,
            },
        }, {}, {
            id = "reader",
            name = "Reader",
            version = "1.0.0",
            repo = "ZenLabs",
            installed = status ~= "uninstalled",
            update_available = status == "update" or status == "ignored",
            update_ignored = status == "ignored",
        }, 0, 0, 300, { meta_suffix = "" })
        hit_callbacks["package:reader:"]()
        local expected_tab = page ~= "category_details" and status == "update" and "release_notes" or nil
        assert(opened_update_details[4] == expected_tab)
        assert(table.concat(painted_text, "\n"):find("v1.0.0 • ZenLabs", 1, true))
    end
end

painted_text = {}
painted_images = {}
local readerbackdrop_view = {
    app = {
        state = { active_tab = "search", queue = {} },
        package_disabled = function() return false end,
        perform_package_action = function() end,
        show_package_details = function() end,
    },
}
local readerbackdrop_package = {
    id = "readerbackdrop-moonlight",
    name = "Moonlight",
    version = "9.9.9",
    repo = "ReaderBackdrop",
    category = "wallpapers",
    platforms = { "koreader" },
    tags = { "illustration" },
    icon_url = "/packages/readerbackdrop-moonlight/preview",
    stars = "42",
}
Cards.package(readerbackdrop_view, {}, readerbackdrop_package, 0, 0, 300, { compact = true })
assert(table.concat(painted_text, "\n"):find("Wallpaper • Transparent", 1, true))
assert(not table.concat(painted_text, "\n"):find("v9.9.9", 1, true))
assert(painted_images["downloads.svg"] and not painted_images["star.filled.svg"])
assert(not painted_images["unverified.svg"] and not painted_images["verified.svg"])
painted_text = {}
painted_images = {}
readerbackdrop_package.installed = true
readerbackdrop_view.app.state.active_tab = "installed"
Cards.package(readerbackdrop_view, {}, readerbackdrop_package, 0, 0, 300, { compact = true })
assert(painted_images["downloads.svg"] and painted_images["checkmark.svg"])
assert(painted_text_x["42"] < painted_images["downloads.svg"].x)
assert(painted_images["downloads.svg"].x < painted_images["checkmark.svg"].x)
readerbackdrop_package.installed = nil
readerbackdrop_view.app.state.active_tab = "search"
painted_text = {}
readerbackdrop_package.icon_url = "/packages/readerbackdrop-opaque/preview"
Cards.package(readerbackdrop_view, {}, readerbackdrop_package, 0, 0, 300, { compact = true })
assert(table.concat(painted_text, "\n"):find("Wallpaper • Opaque", 1, true))
painted_text = {}
readerbackdrop_package.icon_url = "/packages/readerbackdrop-unknown/preview"
Cards.package(readerbackdrop_view, {}, readerbackdrop_package, 0, 0, 300, { compact = true })
assert(table.concat(painted_text, "\n"):find("Wallpaper", 1, true))
assert(not table.concat(painted_text, "\n"):find("ReaderBackdrop", 1, true))
assert(not table.concat(painted_text, "\n"):find("Transparent", 1, true))
assert(not table.concat(painted_text, "\n"):find("Opaque", 1, true))
painted_text = {}
readerbackdrop_package.category = "screensavers"
Cards.package(readerbackdrop_view, {}, readerbackdrop_package, 0, 0, 300, { compact = true })
assert(table.concat(painted_text, "\n"):find("Screensaver", 1, true))
assert(not table.concat(painted_text, "\n"):find("ReaderBackdrop", 1, true))

painted_images = {}
Cards.source({
    app = {
        repo_icon_file = function() return "readerbackdrop.svg" end,
        show_source_details = function() end,
    },
}, {}, { name = "ReaderBackdrop", url = "https://www.readerbackdrop.com", default = true }, 0, 0, 300, { height = 100 })
assert(not painted_images["unverified.svg"] and not painted_images["verified.svg"])

package.preload["ui/font"] = function() return {} end
package.preload["ui/inline_icon_map"] = function()
    local icons = { painted = {} }
    function icons.paint(_bb, name, _x, _y, _w, _h, opts) icons.painted[name] = opts or {} end
    return icons
end
package.preload["ui/markdown"] = function()
    return {
        parse = dofile(root .. "/ui/markdown.lua").parse,
        base_url = function() return "" end,
        source_base_url = function() return "" end,
        public_image_base_url = function() return "" end,
    }
end
local rendered_detail_blocks
package.preload["ui/markdown_renderer"] = function()
    return { render = function(_i, _j, blocks) rendered_detail_blocks = blocks return 0 end }
end
package.preload["ui/scroll"] = function()
    return {
        set_list_bounds = function() end,
        scrolled_list = function(_i, _j, entries, _k, y, _l, _m, _n, row_h, gap, draw)
            for index, entry in ipairs(entries) do
                draw(entry, y + (index - 1) * (row_h + gap), false, index, #entries)
            end
            return 0
        end,
    }
end
local Pages = require("ui/pages")
painted_text = {}
local load_more_calls = 0
local rendered_screensavers = 0
local screensavers = {}
for index = 1, 50 do
    table.insert(screensavers, {
        id = "readerbackdrop-" .. tostring(index),
        name = "Screensaver " .. tostring(index),
        repo = "ReaderBackdrop",
        category = "wallpapers",
    })
end
local screensaver_view = {
    app = {
        state = {
            page = "category_details",
            current_category = { id = "wallpapers" },
            readerbackdrop = { enabled = true, page = 1, total_pages = 44 },
        },
        package_disabled = function() return false end,
        package_icon_file = function()
            rendered_screensavers = rendered_screensavers + 1
            return "screensavers.svg", true
        end,
        show_package_details = function() end,
        load_more_readerbackdrop = function() load_more_calls = load_more_calls + 1 end,
    },
}
Pages.packages_page(screensaver_view, {}, 0, 0, 300, 300, 0, "Screensavers", "category", screensavers, {}, "")
assert(table.concat(painted_text, "\n"):find("Load more wallpapers", 1, true))
assert(table.concat(painted_text, "\n"):find("24 of 10 loaded", 1, true))
assert(rendered_screensavers == 24)
hit_callbacks["readerbackdrop-load-more"]()
assert(load_more_calls == 1)
screensaver_view.app.state.readerbackdrop = { enabled = true, page = 1, total_pages = 1, package_ids = {} }
rendered_screensavers = 0
painted_text = {}
Pages.packages_page(screensaver_view, {}, 0, 0, 300, 300, 0, "Screensavers", "category", screensavers, {}, "")
assert(rendered_screensavers == 50 and not table.concat(painted_text, "\n"):find("Load more", 1, true))
-- Without the ReaderBackdrop source the category is an ordinary package list.
screensaver_view.app.state.readerbackdrop = { enabled = false, page = 1, total_pages = 44 }
rendered_screensavers = 0
painted_text = {}
Pages.packages_page(screensaver_view, {}, 0, 0, 300, 300, 0, "Screensavers", "category", screensavers, {}, "")
assert(rendered_screensavers == 50 and not table.concat(painted_text, "\n"):find("Load more", 1, true))

painted_text = {}
local opened_folder
local installed_view = {
    app = {
        state = { page = "installed", active_tab = "installed", queue = {}, filters = { installed = "" } },
        package_disabled = function() return false end,
        package_icon_file = function() return "image.svg", true end,
        show_package_details = function() end,
        show_installed = function(_i, id) opened_folder = id end,
    },
}
local installed_images = {
    { id = "clouds", name = "Clouds", repo = "ReaderBackdrop", category = "wallpapers" },
    { id = "books", name = "Books", repo = "ReaderBackdrop", category = "screensavers" },
    { id = "reader", name = "Reader", repo = "ZenLabs", category = "applications" },
}
Pages.packages_page(installed_view, {}, 0, 0, 300, 300, 0, "Installed", "installed",
    { installed_images[3] }, installed_images, "")
assert(painted_text[1] == "Reader")
assert(painted_text[#painted_text - 3] == "Screensavers")
assert(painted_text[#painted_text - 1] == "Wallpapers")
assert(table.concat(painted_text, "\n"):find("ZenLabs", 1, true))
assert(painted_images["screensaver.svg"] and painted_images["wallpaper.svg"])
assert(hit_callbacks["installed-folder:screensavers"] and hit_callbacks["installed-folder:wallpapers"])
assert(not hit_callbacks["package:clouds:"] and not hit_callbacks["package:books:"])
assert(not table.concat(painted_text, "\n"):find("Update available", 1, true))
installed_images[1].update_available = true
painted_text = {}
Pages.packages_page(installed_view, {}, 0, 0, 300, 300, 0, "Installed", "installed",
    { installed_images[3] }, installed_images, "")
assert(table.concat(painted_text, "\n"):find("1 packages · Update available", 1, true))
installed_images[1].update_available = nil
hit_callbacks["installed-folder:screensavers"]()
assert(opened_folder == "screensavers")
hit_callbacks["installed-folder:wallpapers"]()
assert(opened_folder == "wallpapers")
installed_view.app.state.installed_folder = "wallpapers"
painted_text = {}
Pages.packages_page(installed_view, {}, 0, 0, 300, 300, 0, "Wallpapers", "installed",
    { installed_images[1] }, installed_images, "")
local installed_image_text = table.concat(painted_text, "\n")
assert(installed_image_text:find("Wallpaper", 1, true))
assert(not installed_image_text:find("Screensaver", 1, true))
assert(not installed_image_text:find("ReaderBackdrop", 1, true))

local screensaver_details_view = {
    app = {
        state = {
            current_package = {
                id = "readerbackdrop-empty",
                name = "Empty description",
                category = "screensavers",
                description = "",
                icon_url = "/packages/readerbackdrop-empty/preview",
            },
            queue = {},
            details_tab = "readme",
        },
        package_disabled = function() return false end,
        package_icon_file = function() return "screensavers.svg", true end,
        show_package_details = function() end,
    },
}
Pages.package_details(screensaver_details_view, {}, 0, 0, 300, 600, 0)
assert(#rendered_detail_blocks == 1 and rendered_detail_blocks[1].kind == "image")

screensaver_details_view.app.state.show_readme_images = false
Pages.package_details(screensaver_details_view, {}, 0, 0, 300, 600, 0)
assert(#rendered_detail_blocks == 0)
screensaver_details_view.app.state.current_package.category = "wallpapers"
Pages.package_details(screensaver_details_view, {}, 0, 0, 300, 600, 0)
assert(#rendered_detail_blocks == 0)
screensaver_details_view.app.state.current_package.github_latest_version = "v2.0.0"
painted_text = {}
Pages.package_details(screensaver_details_view, {}, 0, 0, 300, 600, 0)
assert(table.concat(painted_text, "\n"):find("Latest on GitHub: v2.0.0", 1, true))

local notes_package = screensaver_details_view.app.state.current_package
screensaver_details_view.app.state.details_tab = "release_notes"
notes_package.release_notes_tag = "2.0.0"
local real_time = os.time
os.time = function() return 1790942400 end -- 2026-10-02 12:00 UTC
for _i, locale in ipairs({ "en_US", "es_ES" }) do
    G_reader_settings = { readSetting = function() return locale end }
    gettext.translation = {}
    local i18n = dofile(root .. "/i18n.lua")
    i18n.install()
    local date = locale == "en_US" and "10/2/2026" or "02/10/2026"
    local old_date = locale == "en_US" and "9/1/2026" or "01/09/2026"
    local today = locale == "en_US" and "Today" or "Hoy"
    local old_relative = locale == "en_US" and "31 days ago" or "31 días atrás"
    for _j, case in ipairs({
        { notes = "# v2.0.0 · 2026-10-02\n\nNew\n\n# v1.0.0 · 2026-09-01\n\nOld",
            heading = "v2.0.0", date = date .. " (" .. today .. ")" },
        { notes = "# v2.0.0\n\nLegacy notes", heading = "v2.0.0" },
        { notes = "# v1.0.0 · 2026-09-01\n\nOther release", heading = "v1.0.0",
            date = old_date .. " (" .. old_relative .. ")" },
        { notes = "# v1.2.0-beta2 · 2026-09-21\n\nWhat's Changed\n\n- New feature",
            heading = "v1.2.0-beta2", date = locale == "en_US" and "9/21/2026 (11 days ago)"
                or "21/09/2026 (11 días atrás)" },
    }) do
        notes_package.release_notes = case.notes
        Pages.package_details(screensaver_details_view, {}, 0, 0, 300, 600, 0)
        assert(rendered_detail_blocks[1].text == case.heading)
        if case.date then
            assert(rendered_detail_blocks[2].text == case.date)
            assert(rendered_detail_blocks[2].kind == "paragraph" and rendered_detail_blocks[2].role == "tiny")
        else
            assert(#rendered_detail_blocks == 2 and rendered_detail_blocks[2].text == "Legacy notes")
        end
        if case.notes:find("Old", 1, true) then
            assert(rendered_detail_blocks[3].text == "New")
            assert(rendered_detail_blocks[4].text == "v1.0.0")
            assert(rendered_detail_blocks[5].text == old_date .. " (" .. old_relative .. ")")
            assert(rendered_detail_blocks[5].role == "tiny")
            assert(rendered_detail_blocks[6].text == "Old")
        end
        for _k, block in ipairs(rendered_detail_blocks) do
            assert(not tostring(block.text):find("Version: ", 1, true))
        end
        assert(notes_package.release_notes == case.notes)
    end
    i18n.uninstall()
end
-- Repaints hand the renderer the same parsed blocks so it can reuse its measurements;
-- the localized, relative date lines are rebuilt on a new day or language.
do (function()
    local locale = "en_US"
    G_reader_settings = { readSetting = function() return locale end }
    gettext.translation = {}
    local i18n = dofile(root .. "/i18n.lua")
    i18n.install()
    os.time = function() return 1790942400 end -- 2026-10-02 12:00 UTC
    notes_package.release_notes = "# v3.0.0 · 2026-10-02\n\nCached"
    Pages.package_details(screensaver_details_view, {}, 0, 0, 300, 600, 0)
    local first = rendered_detail_blocks
    assert(first[2].text == "10/2/2026 (Today)")
    Pages.package_details(screensaver_details_view, {}, 0, 0, 300, 600, 0)
    assert(rendered_detail_blocks == first, "same release notes must reuse the parsed blocks")

    os.time = function() return 1790942400 + 86400 end
    Pages.package_details(screensaver_details_view, {}, 0, 0, 300, 600, 0)
    assert(rendered_detail_blocks ~= first)
    assert(rendered_detail_blocks[1].text == "v3.0.0")
    assert(rendered_detail_blocks[2].text == "10/2/2026 (Yesterday)")
    i18n.uninstall()

    locale = "es_ES"
    gettext.translation = {}
    i18n = dofile(root .. "/i18n.lua")
    i18n.install()
    Pages.package_details(screensaver_details_view, {}, 0, 0, 300, 600, 0)
    assert(rendered_detail_blocks[2].text == "02/10/2026 (Ayer)")
    i18n.uninstall()
end)() end

do (function()
    local readme_view = {
        app = {
            state = {
                current_package = {
                    id = "readme-cache", name = "Readme cache", category = "tools",
                    description = "Desc", readme = "# Title\n\nBody",
                },
                queue = {},
                details_tab = "readme",
            },
            package_disabled = function() return false end,
            package_icon_file = function() return "tools.svg", true end,
            show_package_details = function() end,
        },
    }
    Pages.package_details(readme_view, {}, 0, 0, 300, 600, 0)
    local first = rendered_detail_blocks
    local title_index
    for index, block in ipairs(first) do
        if block.text == "Title" then title_index = index end
    end
    assert(title_index and first[title_index + 1].text == "Body")
    Pages.package_details(readme_view, {}, 0, 0, 300, 600, 0)
    assert(rendered_detail_blocks[title_index] == first[title_index], "same README must reuse the parsed blocks")
    assert(rendered_detail_blocks[title_index + 1] == first[title_index + 1])
end)() end

os.time = real_time
G_reader_settings = nil
gettext.translation = {}

package.preload["ui/geometry"] = function() return { new = function(_i, value) return value end } end
local Header = require("ui/header")
assert(Header.page_title({ app = { state = {
    page = "installed", installed_folder = "wallpapers",
    visible_packages = { installed_images[1] },
} } }) == "Wallpapers (1)")
assert(Header.page_title({ app = { state = {
    page = "category_details",
    current_category = { id = "screensavers", label = "Screensavers" },
    readerbackdrop = { enabled = true, total = 2083 },
} } }) == "Screensavers (2083)")
assert(Header.page_title({ app = { state = {
    page = "category_details",
    current_category = { id = "wallpapers", label = "Wallpapers" },
    readerbackdrop = { enabled = true, total = 42 },
} } }) == "Wallpapers (42)")
assert(Header.page_title({ app = { state = {
    page = "category_details",
    current_category = { id = "wallpapers", label = "Wallpapers" },
    readerbackdrop = { enabled = true },
} } }) == "Wallpapers (10)")
assert(Header.page_title({ app = { state = {
    page = "source_details",
    current_repo = { name = "ReaderBackdrop" },
    readerbackdrop = {},
} } }) == "ReaderBackdrop (2085)")

for _i, case in ipairs({
    { page = "advanced_settings", title = "Advanced" },
    { page = "updates_settings", title = "Updates" },
    { page = "about_settings", title = "About" },
    { page = "installed", title = "Wallpapers", state = { installed_folder = "wallpapers" }, callback = "close_installed_folder" },
    { page = "category_details", title = "Category", callback = "go_back" },
    { page = "readerbackdrop_groups", title = "Tags", state = { readerbackdrop = { groups = { kind = "tags" } } }, callback = "go_back" },
    { page = "source_details", title = "Source", callback = "show_sources" },
    { page = "package_details", title = "Package", state = { current_package = { name = string.rep("W", 60) } }, callback = "go_back_from_details" },
    { page = "queue", title = "Queue", callback = "close_queue" },
}) do
    for _j, width in ipairs({ 300, 160 }) do
        hit_callbacks, hit_boxes, focus_boxes = {}, {}, {}
        gettext.translation = { [case.title] = width == 300 and case.title or string.rep("W", 60) }
        local backs = 0
        local view = { app = {
            state = { page = case.page, filters = { installed = "", category = "" } },
            queue_count = function() return 0 end,
            installed_update_count = function() return 0 end,
            [case.callback or "show_settings"] = function() backs = backs + 1 end,
        } }
        for key, value in pairs(case.state or {}) do view.app.state[key] = value end
        Header.draw(view, {}, 10, 20, width)
        local title = Header.page_title(view)
        local back = assert(hit_boxes.back)
        local settings = case.callback == nil
        assert(back.x == (settings and 44 or 18) and back.y == (settings and 27 or 26)
            and back.h == (settings and 44 or 46))
        assert(back.w == (settings and 58 or 52) + math.min(width - (settings and 152 or 118), #title + 8),
            "back feedback must cover the arrow, gap, title and right padding")
        assert(back.x + back.w <= hit_boxes[settings and "close-settings" or "actions"].x - 8)
        assert(not hit_boxes["back-title"], "title bars must use one back hitbox")
        local focus = assert(focus_boxes.back)
        assert(focus.x == back.x and focus.y == back.y and focus.w == back.w and focus.h == back.h)
        hit_callbacks.back()
        focus.callback()
        assert(backs == 2)
    end
end
gettext.translation = {}

local queue_closed = false
Header.draw({ app = {
    state = { page = "queue", queue_running = false },
    queue_count = function() return 0 end,
    close_queue = function() queue_closed = true end,
    show_actions = function() end,
} }, {}, 0, 0, 300)
assert(type(hit_callbacks.back) == "function")
hit_callbacks.back()
assert(queue_closed)

do
    require("ui/font").getFace = function(_self, _name, size) return size end
    local qr_url
    local function details_view(state, can_qr)
        state.page = state.page or "package_details"
        return { app = {
            state = state,
            can_show_qr_code = function() return can_qr end,
            show_qr_code = function(_i, url) qr_url = url end,
            go_back_from_details = function() end,
            show_actions = function() end,
        } }
    end
    hit_callbacks, hit_boxes, focus_boxes = {}, {}, {}
    local view = details_view({ current_package = { name = "Home", source = "https://github.com/o/home.git" } }, true)
    Header.draw(view, {}, 10, 20, 300)
    local qr, actions, back = assert(hit_boxes["package-qr"]), assert(hit_boxes.actions), assert(hit_boxes.back)
    assert(qr.y == actions.y and qr.w == actions.w and qr.h == actions.h)
    assert(qr.x + qr.w < actions.x, "QR button sits left of the actions menu")
    assert(back.x + back.w <= qr.x - 8, "the title/back hitbox must stop before the QR button")
    assert(view.koreader_menu_tap_guard.x < qr.x, "the KOReader menu tap guard must cover the QR button")
    hit_callbacks["package-qr"]()
    assert(qr_url == "https://github.com/o/home")
    qr_url = nil
    focus_boxes["package-qr"].callback()
    assert(qr_url == "https://github.com/o/home")

    -- ReaderBackdrop images link to their page on the site.
    for _i, category in ipairs({ "wallpapers", "screensavers" }) do
        hit_callbacks, hit_boxes, focus_boxes = {}, {}, {}
        qr_url = nil
        Header.draw(details_view({ current_package = {
            id = "readerbackdrop-abc123", name = "Moonlight", repo = "ReaderBackdrop", category = category,
            source = "https://www.readerbackdrop.com/backgrounds/abc123",
        } }, true), {}, 10, 20, 300)
        assert(hit_boxes["package-qr"], "a ReaderBackdrop image needs the QR button: " .. category)
        hit_callbacks["package-qr"]()
        assert(qr_url == "https://www.readerbackdrop.com/backgrounds/abc123")
    end

    for _i, case in ipairs({
        { state = { current_package = { name = "Home" } }, can_qr = true },
        { state = { current_package = { name = "Home", source = "owner/home" } }, can_qr = true },
        { state = { current_package = { name = "Home", source = "https://github.com/o/home" } }, can_qr = false },
        { state = { page = "queue", current_package = { source = "https://github.com/o/home" } }, can_qr = true },
    }) do
        hit_callbacks, hit_boxes, focus_boxes = {}, {}, {}
        local hidden_view = details_view(case.state, case.can_qr)
        hidden_view.app.queue_count = function() return 0 end
        hidden_view.app.close_queue = function() end
        Header.draw(hidden_view, {}, 10, 20, 300)
        assert(not hit_boxes["package-qr"] and not focus_boxes["package-qr"])
        assert(hit_boxes.actions)
    end
end

local folder_closed = 0
local folder_sort
local folder_view = { app = {
    state = { page = "installed", installed_folder = "wallpapers", filters = { installed = "" },
        visible_packages = { installed_images[1] } },
    installed_update_count = function() return 0 end,
    prompt_sort = function(_i, kind) folder_sort = kind end,
    close_installed_folder = function() folder_closed = folder_closed + 1 end,
} }
Header.draw(folder_view, {}, 0, 0, 300)
assert(hit_callbacks.back and not hit_callbacks["back-title"])
assert(hit_callbacks["sort:installed_images"])
hit_callbacks["sort:installed_images"]()
assert(folder_sort == "installed_images")
assert(not hit_callbacks["filter-category:installed"])
hit_callbacks.back()
focus_boxes.back.callback()
assert(folder_closed == 2)

local opened_collections = 0
local opened_tags = 0
local image_browser_view = { app = {
    state = { page = "category_details", current_category = { id = "screensavers", label = "Screensavers" },
        readerbackdrop = { enabled = true, collection_name = "Library", total = 30 }, filters = { category = "" } },
    show_readerbackdrop_groups = function(_i, kind)
        if kind == "collections" then opened_collections = opened_collections + 1
        else opened_tags = opened_tags + 1 end
    end,
} }
Header.draw(image_browser_view, {}, 0, 0, 600)
assert(Header.page_title(image_browser_view) == "Screensavers: Library (30)")
hit_callbacks["readerbackdrop-collections"]()
hit_callbacks["readerbackdrop-categories"]()
assert(opened_collections == 1 and opened_tags == 1)
local tags_box = hit_boxes["readerbackdrop-categories"]
local collections_box = hit_boxes["readerbackdrop-collections"]
assert(tags_box.x + tags_box.w <= collections_box.x
    and hit_boxes["sort:category"].x + hit_boxes["sort:category"].w <= tags_box.x
    and collections_box.x + collections_box.w <= hit_boxes["search:category"].x)
image_browser_view.app.state.readerbackdrop.collection_name = nil
image_browser_view.app.state.readerbackdrop.tag = "quote"
assert(Header.page_title(image_browser_view) == "Screensavers: quote (30)")
image_browser_view.app.state.current_category.id = "wallpapers"
hit_callbacks, hit_boxes, focus_boxes = {}, {}, {}
Header.draw(image_browser_view, {}, 0, 0, 600)
assert(not hit_callbacks["readerbackdrop-collections"] and not focus_boxes["readerbackdrop-collections"])
assert(not hit_callbacks["readerbackdrop-categories"])
assert(hit_callbacks["sort:category"] and hit_callbacks["search:category"])
image_browser_view.app.state.current_category.id = "screensavers"
image_browser_view.app.state.readerbackdrop.enabled = false
hit_callbacks, hit_boxes, focus_boxes = {}, {}, {}
Header.draw(image_browser_view, {}, 0, 0, 600)
assert(not hit_callbacks["readerbackdrop-collections"] and not hit_callbacks["readerbackdrop-categories"],
    "collections and tags come from ReaderBackdrop")
assert(hit_callbacks["sort:category"] and hit_callbacks["search:category"])

local selected_group
local group_list_view = { app = {
    state = { page = "readerbackdrop_groups", readerbackdrop = { groups = { kind = "tags" } }, filters = { readerbackdrop = "" } },
    set_readerbackdrop_category = function(_i, tag) selected_group = tag end,
    set_readerbackdrop_collection = function(_i, collection) selected_group = collection and collection.id or "all" end,
    load_more_readerbackdrop = function() selected_group = "more" end,
    prompt_sort = function(_i, kind) selected_group = "sort:" .. kind end,
    go_back = function() selected_group = "back" end,
} }
painted_text = {}
Pages.packages_page(group_list_view, {}, 0, 0, 600, 800, 0, "", "readerbackdrop", {
    { id = "", name = "All", readerbackdrop_group = "tags" },
    { id = "quote", name = "quote", count = 12, readerbackdrop_group = "tags" },
    { id = "library", name = "Library", count = 30, readerbackdrop_group = "collections" },
    { name = "Load more tags", readerbackdrop_load_more = true },
}, {}, "")
assert(table.concat(painted_text, "\n"):find("12 images", 1, true))
hit_callbacks["readerbackdrop-group:quote"]()
assert(selected_group == "quote")
hit_callbacks["readerbackdrop-group:"]()
assert(selected_group == "")
hit_callbacks["readerbackdrop-group:library"]()
assert(selected_group == "library")
assert(table.concat(painted_text, "\n"):find("Load more tags", 1, true))
hit_callbacks["readerbackdrop-load-more"]()
assert(selected_group == "more")
hit_callbacks = {}
Header.draw(group_list_view, {}, 0, 0, 600)
assert(Header.page_title(group_list_view) == "Tags" and hit_callbacks["search:readerbackdrop"]
    and hit_callbacks["sort:readerbackdrop"])
hit_callbacks["sort:readerbackdrop"]()
assert(selected_group == "sort:readerbackdrop")
group_list_view.app.state.readerbackdrop.groups.kind = "collections"
painted_text = {}
Pages.packages_page(group_list_view, {}, 0, 0, 600, 800, 0, "", "readerbackdrop", {}, {}, "missing")
assert(painted_text[1] == "No collections match the filter.")
hit_callbacks = {}
Header.draw(group_list_view, {}, 0, 0, 600)
assert(Header.page_title(group_list_view) == "Collections" and hit_callbacks["search:readerbackdrop"])
assert(hit_callbacks["sort:readerbackdrop_collections"] and not hit_callbacks["sort:readerbackdrop"])
hit_callbacks["sort:readerbackdrop_collections"]()
assert(selected_group == "sort:readerbackdrop_collections")
group_list_view.app.state.readerbackdrop.groups.kind = "tags"
hit_callbacks.back()
assert(selected_group == "back")
painted_text = {}
Pages.packages_page(group_list_view, {}, 0, 0, 600, 800, 0, "", "readerbackdrop", {}, {}, "missing")
assert(painted_text[1] == "No tags match the filter.")

painted_text = {}
Pages.queue({
    app = {
        state = { queue = {
            { key = "screensaver", name = "Moonlight", action = "install", pkg = { repo = "ReaderBackdrop" } },
            { key = "old-screensaver", name = "Sunlight", action = "uninstall", pkg = { repo = "ReaderBackdrop" } },
            { key = "plugin", name = "Reader", action = "install", pkg = { version = "1.2.3" } },
        } },
        package_icon_file = function() return "package.svg" end,
        show_queue_entry_modify = function() end,
    },
}, {}, 0, 0, 300, 300, 0)
assert(painted_text[2] == "Install screensaver")
assert(painted_text[4] == "Uninstall screensaver")
assert(painted_text[6] == "Install v1.2.3")
local pack_selected
local icon_view = { app = {
    state = { queue = { { key = "solar\0colour.zip", action = "uninstall" } },
        details_tab = "iconpacks", current_package = {
            id = "solar", category = "iconpacks",
            assets = { { asset = "colour.zip" }, { asset = "mono.zip" } },
            installed_assets = { "colour.zip" },
        },
    },
    package_disabled = function() return false end,
    package_icon_file = function() return "theme.svg", true end,
    show_package_details = function() end,
    confirm_package_asset_action = function(_app, _pkg, asset) pack_selected = asset.asset end,
} }
painted_text = {}
Pages.package_details(icon_view, {}, 0, 0, 300, 600, 0)
assert(hit_callbacks["details-tab:iconpacks"] and hit_callbacks["iconpacks:colour.zip"])
assert(table.concat(painted_text, "\n"):find("colour.zip  (installed)", 1, true))
hit_callbacks["iconpacks:mono.zip"]()
assert(pack_selected == "mono.zip")
painted_text = {}
Cards.package(icon_view, {}, {
    id = "solar", category = "iconpacks", installed = true, icon_pack_asset = "colour.zip",
}, 0, 0, 300, { compact = true })
assert(painted_text[#painted_text] == "Queued")
assert(hit_callbacks["package:solar:colour.zip"])
Cards.package(icon_view, {}, {
    id = "solar", category = "iconpacks", installed = true, icon_pack_asset = "mono.zip",
}, 0, 0, 300, { compact = true })
assert(hit_callbacks["package:solar:mono.zip"])

painted_text = {}
Cards.package(icon_view, {}, {
    id = "solar", category = "iconpacks", assets = { { asset = "colour.zip" } },
}, 0, 0, 300, { compact = true })
assert(painted_text[#painted_text] == "Queued")
painted_text = {}
Cards.package(icon_view, {}, {
    id = "solar", category = "iconpacks", assets = { { asset = "mono.zip" } },
}, 0, 0, 300, { compact = true })
assert(painted_text[#painted_text] ~= "Queued")

do
    (function()
        local P, Theme = require("ui/primitives"), require("ui/theme")
        local accent, foreground = {}, 1
        Theme.button_bg, Theme.button_text = accent, foreground
        local labels = {}
        P.center_text_box = function(_i, label, x, y, _w, _h, _role, opts)
            labels[label] = { x = x, y = y, color = opts.color, face = opts.face }
        end
        P.vcenter_text = function(_i, label, _x, _y, _w, _h, _role, opts)
            assert(opts.color == foreground)
        end
        Header.draw_sort_button(icon_view, {}, 0, 0, "category")
        assert(painted_boxes[#painted_boxes].opts.background == accent)
        Header.draw_search_button(icon_view, {}, 0, 0, "category")
        assert(painted_boxes[#painted_boxes].opts.background == accent)
        Header.draw_installed_category_button({ app = { state = { filters = { installed = "" } } } }, {}, 0, 0)
        assert(painted_boxes[#painted_boxes].opts.background == accent)
        for _i, id in ipairs({ "sort:category", "search:category", "filter-category:installed" }) do
            assert(hit_boxes[id].radius == 21 and focus_boxes[id].radius == 21,
                "toolbar feedback must match the pill for touch and D-pad presses")
        end
        local icons = require("ui/inline_icon_map").painted
        assert(icons.sort.invert and icons.search.invert and icons.filter.invert,
            "toolbar icons must contrast with the accent pill")

        painted_boxes = {}
        Pages.package_details(icon_view, {}, 0, 0, 300, 600, 0)
        local selected = labels["Icon Packs"]
        assert(selected.color == foreground)
        local selected_background
        for _i, box in ipairs(painted_boxes) do
            if box.x == selected.x and box.y == selected.y then selected_background = box.opts.background end
        end
        assert(selected_background == accent)
        assert(hit_boxes["details-tab:iconpacks"].radius == 19 and focus_boxes["details-tab:iconpacks"].radius == 19,
            "details tab feedback must match its pill")

        require("zenpm_constants").TABS = { { id = "home" }, { id = "installed" } }
        P.center_text = function(_i, label) return { w = #label, h = 1 } end
        painted_boxes, painted_rects = {}, {}
        require("ui/nav").draw({ app = {
            state = { active_tab = "home" },
            installed_update_count = function() return 1 end,
        } }, {}, 0, 0, 300, 78)
        assert(painted_rects[#painted_rects].color == accent, "active tabs must use the accent")
        assert(painted_boxes[#painted_boxes].opts.background == accent, "badges must use the accent")
        assert(labels["1"].color == foreground)
        assert(labels["1"].face == nil, "single digits keep the role face")
        require("ui/font").getFace = function(_self, _name, size) return size end
        require("ui/nav").draw({ app = {
            state = { active_tab = "home" },
            installed_update_count = function() return 12 end,
        } }, {}, 0, 0, 300, 78)
        assert(labels["12"].face == "px:12", "two digits fit half the badge, converted from pixels for getFace")
        require("ui/images").custom_icon = function(name)
            return name == "more_vertical" and "/custom/more_vertical.svg" or nil
        end
        Header.draw_actions(icon_view, {}, 0, 0)
        assert(painted_images["/custom/more_vertical.svg"].is_icon)
    end)()
end

print("cards tests passed")
