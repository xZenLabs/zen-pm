-- Bottom tab bar rendering for AppView. Takes the AppView instance to register
-- per-tab hitboxes.

local Constants = require("zenpm_constants")
local Font = require("ui/font")
local Images = require("ui/images")
local P = require("ui/primitives")
local Scale = require("ui/scale")
local Theme = require("ui/theme")
local _ = require("gettext")

local Nav = {}

local function tab_label(tab_id)
    if tab_id == "home" then
        return _("Featured")
    elseif tab_id == "categories" then
        return _("Categories")
    elseif tab_id == "installed" then
        return _("Installed")
    elseif tab_id == "debug" then
        return _("Debug")
    elseif tab_id == "search" then
        return _("Discover")
    end
    return tostring(tab_id or "")
end

local ICONS = {
    home = "star.svg",
    categories = "categories.svg",
    installed = "packages.svg",
    debug = "debug.svg",
    search = "discover.svg",
}

function Nav.draw(view, bb, x, y, w, h)
    local tab_w = math.floor(w / #Constants.TABS)
    P.box(bb, x, y, w, h, { border = false, background = Theme.bg })
    P.rect(bb, x, y, w, Theme.scale(2), Theme.muted)
    for i, tab in ipairs(Constants.TABS) do
        local label = tab_label(tab.id)
        local tx = x + (i - 1) * tab_w
        local tw = i == #Constants.TABS and (w - (i - 1) * tab_w) or tab_w
        local icon_size = Theme.scale(36)
        if not P.image(bb, Images.asset(ICONS[tab.id] or "packages.svg"), tx + math.floor((tw - icon_size) / 2), y + Theme.scale(5), icon_size, icon_size, { is_icon = true }) then
            P.center_text(bb, label:sub(1, 1), tx, y + Theme.scale(14), tw, "heading", { bold = true })
        end
        local label_size = P.center_text(bb, label, tx, y + Theme.scale(44), tw, "nav")
        if view.app.state.active_tab == tab.id then
            local ux = tx + math.max(0, math.floor((tw - label_size.w) / 2))
            P.rect(bb, ux, y + h - Theme.scale(5), label_size.w, Theme.scale(3), Theme.button_bg)
        end
        if tab.id == "installed" then
            local updates = view.app:installed_update_count()
            if updates > 0 then
                local badge_s = Theme.scale(24)
                local badge_x = tx + tw - badge_s - Theme.scale(8)
                local badge_y = y + Theme.scale(5)
                P.box(bb, badge_x, badge_y, badge_s, badge_s, {
                    border = false,
                    background = Theme.button_bg,
                    radius = math.floor(badge_s / 2),
                })
                local badge_face = updates >= 10 and Font:getFace("smallinfofont", Scale.font_from_px(math.floor(badge_s / 2))) or nil
                P.center_text_box(bb, tostring(updates), badge_x, badge_y - Theme.scale(3), badge_s, badge_s, "tiny", { bold = true, color = Theme.button_text, face = badge_face })
            end
        end
        local callback = function() view.app:navigate(tab.id) end
        P.hit(view, tx, y, tw, h, callback, "tab:" .. tab.id)
        if P.focus_target(view, "tab:" .. tab.id, tx, y, tw, h, callback, { focus_type = "tab" }) then
            P.focus_outline(bb, tx, y, tw, h)
        end
    end
end

function Nav.draw_queue_banner(view, bb, x, y, w, h)
    P.box(bb, x, y, w, h, { border = false, background = Theme.panel })
    P.rect(bb, x, y, w, Theme.scale(2), Theme.muted)
    local pad = Theme.metrics().pad
    local chevron_s = Theme.scale(28)
    local count = view.app:queue_count()
    local label = count == 1 and _("1 package queued") or string.format(_("%d packages queued"), count)
    P.vcenter_text(bb, label, x + pad, y, w - pad * 2 - chevron_s, h, "small", { bold = true })
    P.image(bb, Images.asset("chevron.up.svg"), x + w - pad - chevron_s, y + math.floor((h - chevron_s) / 2), chevron_s, chevron_s, { is_icon = true })
    local callback = function() view.app:show_queue() end
    P.hit(view, x, y, w, h, callback, "queue-banner")
    P.focus_control(view, bb, "queue-banner", x, y, w, h, callback, { focus_type = "queue_banner" })
end

local PROGRESS_PAD_Y = 10
local PROGRESS_BAR_H = 10
local PROGRESS_BAR_GAP = 8

-- Height of the progress banner: two lines of text over a bar.
function Nav.progress_banner_height()
    local line_h = P.text_size("Ag", Theme.scale(200), "small", { bold = true }).h
    return Theme.scale(PROGRESS_PAD_Y) * 2 + line_h * 2 + Theme.scale(PROGRESS_BAR_GAP) + Theme.scale(PROGRESS_BAR_H)
end

-- The queue's progress, where the queue banner goes. progress is what
-- App:package_progress_view returns. repaint is true when only the banner is
-- redrawn: its hitbox and focus target are already registered.
function Nav.draw_progress_banner(view, bb, x, y, w, h, progress, repaint)
    P.box(bb, x, y, w, h, { border = false, background = Theme.panel })
    P.rect(bb, x, y, w, Theme.scale(2), Theme.muted)
    local pad = Theme.metrics().pad
    local top = y + Theme.scale(PROGRESS_PAD_Y)
    local bar_h = Theme.scale(PROGRESS_BAR_H)
    local bar_y = y + h - Theme.scale(PROGRESS_PAD_Y) - bar_h
    local text_h = bar_y - Theme.scale(PROGRESS_BAR_GAP) - top

    -- The cancel button: an X in a square as tall as the banner, so it is
    -- easy to hit. The rest of the banner opens the queue.
    local right = x + w - pad
    local close_x, close_w
    if progress.cancellable then
        local close_s = Theme.scale(28)
        close_w = close_s + pad * 2
        close_x = x + w - close_w
        P.image(bb, Images.asset("close.svg"), close_x + pad, top + math.floor((text_h - close_s) / 2),
            close_s, close_s, { is_icon = true })
        right = close_x - Theme.scale(4)
    end
    if progress.percent then
        local percent_text = tostring(progress.percent) .. "%"
        local percent_w = P.text_size(percent_text, w, "default", { bold = true }).w
        right = right - percent_w
        P.vcenter_text(bb, percent_text, right, top, percent_w, text_h, "default", { bold = true })
        right = right - Theme.scale(12)
    end
    local text_w = right - x - pad
    local title = P.text(bb, progress.title, x + pad, top, text_w, "small", { bold = true })
    P.text(bb, progress.detail, x + pad, top + title.h, text_w, "small")

    local border = math.max(1, Theme.scale(2))
    local bar_w = w - pad * 2
    P.border(bb, x + pad, bar_y, bar_w, bar_h, border, Theme.border, math.floor(bar_h / 2), Theme.bg)
    local fill = progress.fill and math.max(0, math.min(1, progress.fill)) or 0
    local fill_w = math.floor((bar_w - border * 2) * fill)
    if fill_w > 0 then
        P.rounded_rect(bb, x + pad + border, bar_y + border, fill_w, bar_h - border * 2, Theme.ink,
            math.floor((bar_h - border * 2) / 2))
    end
    if repaint then return end
    local body_w = close_x and close_x - x or w
    local callback = function() view.app:show_package_progress_queue() end
    P.hit(view, x, y, body_w, h, callback, "progress-banner")
    P.focus_control(view, bb, "progress-banner", x, y, body_w, h, callback, { focus_type = "queue_banner" })
    if close_x then
        local cancel = function() view.app:cancel_package_progress() end
        P.hit(view, close_x, y, close_w, h, cancel, "progress-banner-cancel")
        P.focus_control(view, bb, "progress-banner-cancel", close_x, y, close_w, h, cancel)
    end
end

return Nav
