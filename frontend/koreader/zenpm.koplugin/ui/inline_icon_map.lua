local Font = require("ui/font")
local TextWidget = require("ui/widget/textwidget")

local M = {}

-- Inline icon -> Material Design icon, bundled as assets/settings_<icon>.svg (ZenOS's naming).
local mdi_icons = {
    filter = "filter_variant",
    search = "magnify",
    sort = "sort",
    sort_asc = "sort_alphabetical_ascending",
    sort_desc = "sort_alphabetical_descending",
    date = "clock_outline",
    star = "star",
    clear = "sort_variant_remove",
    info = "information_outline",
    details = "information_outline",
    update = "arrow_up_circle_outline",
    upgrade = "arrow_up_circle_outline",
    ignore_updates = "sync_off",
    allow_updates = "sync",
    refresh = "refresh",
    sources = "source_branch",
    settings_bug = "bug",
    settings = "cog",
    disable = "stop",
    downgrade = "source_branch",
    uninstall = "close",
    enable = "play",
    remove = "minus",
    remove_queue = "trash_can_outline",
    qrcode = "qrcode",
    wallabag = "bookmark_plus",
    browser = "open_in_new",
    plugin = "power_plug",
    scan_plugins = "barcode_scan",
    download = "download",
    title = "sort_alphabetical_variant",
    wallpaper = "wallpaper",
    settings_advanced = "tools",
}

--- Icon file: a ZenOS icon pack's `name` or settings_<icon> artwork, else the bundled SVG.
function M.file(name)
    local Images = require("ui/images")
    local mdi = mdi_icons[name]
    return Images.custom_icon(name) or mdi and Images.asset("settings_" .. mdi .. ".svg") or nil
end

--- Paints the icon centered in the box. opts: size (cap), invert, dim.
function M.paint(bb, name, x, y, w, h, opts)
    opts = opts or {}
    local P = require("ui/primitives")
    local size = math.min(w, h, opts.size or w)
    local icon_x, icon_y = x + math.floor((w - size) / 2), y + math.floor((h - size) / 2)
    local painted = P.image(bb, M.file(name), icon_x, icon_y, size, size,
        { is_icon = true, invert = opts.invert })
    if painted and opts.dim then P.dim(bb, icon_x, icon_y, size, size) end
    return painted
end

local function label_icon_size()
    return require("device").screen:scaleBySize(22)
end

local spacers = { "\u{2003}", "\u{2002}", " ", "\u{2009}", "\u{200A}" }

local function text_width(text, face)
    local widget = TextWidget:new{
        text = text,
        face = face,
        bold = true,
    }
    local width = widget:getSize().w
    widget:free()
    return width
end

-- Blank label prefix as wide as the icon column; apply_dialog paints the icon over it.
local prefix, prefix_face
local function label_prefix()
    local face = Font:getFace("cfont", 20)
    if prefix and prefix_face == face then return prefix end
    local target_width = label_icon_size() + require("device").screen:scaleBySize(8)
    local text, width = "", 0
    while width < target_width do
        local next_text
        local next_width = width
        for _i, spacer in ipairs(spacers) do
            local candidate = text .. spacer
            local candidate_width = text_width(candidate, face)
            if candidate_width <= target_width and candidate_width > next_width then
                next_text = candidate
                next_width = candidate_width
            end
        end
        if not next_text then break end
        text = next_text
        width = next_width
    end
    prefix, prefix_face = text, face
    return prefix
end

function M.label(name, text)
    return M.file(name) and (label_prefix() .. text) or text
end

function M.apply_dialog(dialog)
    local button_table = dialog.buttontable or dialog.button_table
    if not button_table then return end
    local size = label_icon_size()
    for i, row in ipairs(dialog.buttons) do
        for j, entry in ipairs(row) do
            local name = entry.zenpm_icon
            if name and M.file(name) then
                local label = button_table.buttons_layout[i][j].label_widget
                local paint = label.paintTo
                function label:paintTo(bb, x, y)
                    paint(self, bb, x, y)
                    M.paint(bb, name, x, y, size, self:getSize().h)
                end
            end
        end
    end
end

return M
