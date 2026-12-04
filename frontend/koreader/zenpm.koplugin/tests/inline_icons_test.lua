local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. package.path

package.preload["ui/font"] = function()
    return { getFace = function() return {} end }
end
package.preload["ui/widget/textwidget"] = function()
    return { new = function(_i, options)
        return { getSize = function() return { w = #options.text, h = 24 } end, free = function() end }
    end }
end
package.preload["device"] = function()
    return { screen = { scaleBySize = function(_i, value) return value end } }
end
local files = {}
package.preload["ui/images"] = function()
    return {
        custom_icon = function(name) return files[name] end,
        asset = function(name) return files[name] or "/assets/" .. name end,
    }
end
local image, dimmed
local image_ok = true
package.preload["ui/primitives"] = function()
    return {
        image = function(_i, file, x, y, w, h, opts)
            image = { file = file, x = x, y = y, w = w, h = h, opts = opts }
            return file ~= nil and image_ok
        end,
        dim = function(_i, x, y, w, h) dimmed = { x = x, y = y, w = w, h = h } end,
    }
end

local Icons = require("ui/inline_icon_map")

-- Every icon ships as a Material Design SVG: no glyph font is involved.
assert(Icons.file("search") == "/assets/settings_magnify.svg")
assert(Icons.file("details") == Icons.file("info"))
assert(Icons.file("missing") == nil)
local assets = root .. "/assets/"
for _i, name in ipairs({ "filter", "search", "sort", "sort_asc", "sort_desc", "date", "star", "clear", "info",
        "details", "update", "upgrade", "ignore_updates", "allow_updates", "refresh", "sources", "settings_bug",
        "settings", "disable", "downgrade", "uninstall", "enable", "remove", "remove_queue", "qrcode", "wallabag",
        "browser", "plugin", "scan_plugins", "download", "title", "wallpaper", "settings_advanced" }) do
    local file = assert(Icons.file(name), name):gsub("^/assets/", assets)
    local handle = assert(io.open(file), "missing bundled icon for " .. name)
    assert(handle:read("*a"):find('viewBox="0 0 24 24"', 1, true), file)
    handle:close()
end

Icons.paint({}, "search", 10, 20, 24, 42, { invert = true })
assert(image.file == "/assets/settings_magnify.svg" and image.x == 10 and image.y == 29)
assert(image.w == 24 and image.h == 24 and image.opts.is_icon and image.opts.invert)
assert(dimmed == nil)
Icons.paint({}, "title", 0, 0, 62, 69, { size = 28 })
assert(image.x == 17 and image.y == 20 and image.w == 28 and image.h == 28, "size caps the icon inside its box")
Icons.paint({}, "clear", 7, 0, 28, 42, { dim = true })
assert(dimmed.x == 7 and dimmed.y == 7 and dimmed.w == 28 and dimmed.h == 28, "disabled icons are grayed out")
dimmed, image_ok = nil, false
assert(Icons.paint({}, "clear", 7, 0, 28, 42, { dim = true }) == false and dimmed == nil)
image_ok = true
assert(Icons.paint({}, "missing", 0, 0, 24, 24) == false)

-- Icon packs replace the artwork by ZenPM name or by ZenOS's settings_* name.
files.search = "/pack/search.png"
assert(Icons.file("search") == files.search)
files["settings_sort.svg"] = "/pack/settings_sort.svg"
assert(Icons.file("sort") == "/pack/settings_sort.svg")
files.sort = "/pack/sort.svg"
assert(Icons.file("sort") == "/pack/sort.svg", "a ZenPM-specific icon wins")
files.custom = "/pack/custom.svg"
assert(Icons.file("custom") == files.custom)

-- Dialog labels reserve a blank column that the icon is painted over.
local label = Icons.label("search", "Search")
local blank = label:sub(1, -7)
for _i, spacer in ipairs({ "\u{2003}", "\u{2002}", "\u{2009}", "\u{200A}", " " }) do blank = blank:gsub(spacer, "") end
assert(label:sub(-6) == "Search" and #label > 6 and blank == "", "the prefix is whitespace only")
assert(Icons.label("sort", "Sort"):sub(1, -5) == label:sub(1, -7), "labels must stay aligned")
assert(Icons.label("missing", "Plain") == "Plain")

local paints = 0
local paint_label = function() paints = paints + 1 end
local widget = { paintTo = paint_label, getSize = function() return { w = 100, h = 32 } end }
local plain_widget = { paintTo = paint_label }
local dialog = {
    buttons = { { { zenpm_icon = "search" }, { zenpm_icon = "missing" }, {} } },
    buttontable = { buttons_layout = { { { label_widget = widget }, { label_widget = plain_widget },
        { label_widget = plain_widget } } } },
}
Icons.apply_dialog(dialog)
widget:paintTo({}, 5, 10)
assert(paints == 1 and image.file == files.search and image.x == 5 and image.y == 15)
assert(image.w == 22 and image.h == 22)
assert(plain_widget.paintTo == paint_label, "buttons without an icon must keep native labels")
files.search = nil
widget:paintTo({}, 5, 10)
assert(paints == 2 and image.file == "/assets/settings_magnify.svg", "a disabled pack falls back to the bundled icon")
local input_label = { paintTo = paint_label, getSize = widget.getSize }
Icons.apply_dialog({
    buttons = { { { zenpm_icon = "sort" } } },
    button_table = { buttons_layout = { { { label_widget = input_label } } } },
})
input_label:paintTo({}, 5, 10)
assert(paints == 3 and image.file == "/pack/sort.svg")

print("inline icon tests passed")
