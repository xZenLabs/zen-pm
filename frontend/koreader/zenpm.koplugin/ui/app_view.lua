-- AppView is the root InputContainer for the ZenPM UI. It owns the widget
-- shell: gesture handling, the paint pipeline and shared per-paint state
-- (hitboxes, list_bounds, scrollbar geometry, max_scroll). The actual drawing
-- is delegated to focused modules:
--   ui/header.lua  top bar (header, back, actions, sort)
--   ui/pages.lua   per-page scrollable content
--   ui/nav.lua     bottom tab bar
--   ui/scroll.lua  scrolled lists + scrollbar drag

local Device = require("device")
local Input = require("device/input")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")

local Header = require("ui/header")
local Constants = require("zenpm_constants")
local I18n = dofile(Constants.PLUGIN_DIR .. "/i18n.lua")
local Nav = require("ui/nav")
local P = require("ui/primitives")
local Pages = require("ui/pages")
local Scroll = require("ui/scroll")
local Theme = require("ui/theme")
local _ = require("gettext")

local Screen = Device.screen
local FOCUS_NAVBAR_HOLD_DELAY = 0.4
-- Settings pages one level below the settings root: an east swipe starting in
-- the left third of the screen goes back, matching ZenOS settings pages.
local SWIPE_BACK_PAGES = { advanced_settings = true, updates_settings = true, about_settings = true }
local SWIPE_BACK_EDGE_RATIO = 0.33

local AppView = InputContainer:extend{
    modal = false,
    covers_fullscreen = true,
    stop_events_propagation = true,
}

local function supports_focus_navigation()
    return Device:hasKeys() or Device:hasKeyboard()
end

function AppView:init()
    self.hitboxes = {}
    self.focus_targets = {}
    self.focus_enabled = supports_focus_navigation()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.ges_events = {
        TapZenPM = {
            GestureRange:new{
                ges = "tap",
                range = self.dimen,
            },
        },
        SwipeZenPM = {
            GestureRange:new{
                ges = "swipe",
                range = self.dimen,
            },
        },
        PanZenPM = {
            GestureRange:new{
                ges = "pan",
                range = self.dimen,
            },
        },
        PanReleaseZenPM = {
            GestureRange:new{
                ges = "pan_release",
                range = self.dimen,
            },
        },
    }
    if self.focus_enabled then
        self.key_events = {
            ZenPMBack = { { Input.group.Back } },
            ZenPMShowActions = { { "Menu" } },
            ZenPMPageForward = { { Input.group.PgFwd }, event = "ZenPMScroll", args = 1 },
            ZenPMPageBack = { { Input.group.PgBack }, event = "ZenPMScroll", args = -1 },
        }
        if self.focus_enabled then
            self.key_events.ZenPMFocusUp = { { "Up" }, event = "ZenPMFocusMove", args = { 0, -1 } }
            self.key_events.ZenPMFocusRight = { { "Right" }, event = "ZenPMFocusMove", args = { 1, 0 } }
            self.key_events.ZenPMFocusDown = { { "Down" }, event = "ZenPMFocusMove", args = { 0, 1 } }
            self.key_events.ZenPMFocusLeft = { { "Left" }, event = "ZenPMFocusMove", args = { -1, 0 } }
            self.key_events.ZenPMFocusConfirm = { { "Press" }, { "Return" }, event = "ZenPMFocusConfirm" }
        end
    end
end

function AppView:_focus_target(id)
    for _i, target in ipairs(self.focus_targets or {}) do
        if target.id == id then
            return target
        end
    end
end

function AppView:_set_focus(id)
    local target = self:_focus_target(id)
    if not target then
        return false
    end
    self.focus_key = id
    if target.focus_content then
        self.last_content_focus_key = id
    end
    self:refresh()
    return true
end

function AppView:_find_focus_target(predicate)
    for _i, target in ipairs(self.focus_targets or {}) do
        if predicate(target) then
            return target
        end
    end
end

function AppView:_active_tab_target()
    return self:_find_focus_target(function(target)
        return target.focus_type == "tab" and target.id == "tab:" .. tostring(self.app.state.active_tab)
    end)
end

local function is_down_key(key)
    return key == "Down" or (type(key) == "table" and type(key.match) == "function" and key:match({ "Down" }))
end

function AppView:_cancel_navbar_focus_hold()
    if self._navbar_focus_hold then
        UIManager:unschedule(self._navbar_focus_hold)
        self._navbar_focus_hold = nil
    end
end

function AppView:_focus_navbar()
    local current = self:_focus_target(self.focus_key)
    if current and current.focus_type == "tab" then
        return true
    end
    local tab = self:_active_tab_target()
    return tab and self:_set_focus(tab.id) or false
end

function AppView:onKeyPress(key)
    if self.focus_enabled and is_down_key(key) then
        self:_cancel_navbar_focus_hold()
        self._navbar_focus_hold = function()
            self._navbar_focus_hold = nil
            self:_focus_navbar()
        end
        UIManager:scheduleIn(FOCUS_NAVBAR_HOLD_DELAY, self._navbar_focus_hold)
    end
    return InputContainer.onKeyPress(self, key)
end

function AppView:onKeyRepeat(key)
    if self.focus_enabled and is_down_key(key) then
        return true
    end
    return InputContainer.onKeyRepeat(self, key)
end

function AppView:onKeyRelease(key)
    if self.focus_enabled and is_down_key(key) then
        self:_cancel_navbar_focus_hold()
        return true
    end
end

function AppView:_move_package_focus(target, direction)
    local next_index = (target.list_index or 0) + direction
    if next_index < 1 or next_index > (target.list_count or 0) then
        return false
    end
    local next_target = self:_find_focus_target(function(candidate)
        return candidate.list_group == target.list_group
            and candidate.list_index == next_index
            and candidate.focus_column == target.focus_column
    end)
    if next_target then
        return self:_set_focus(next_target.id)
    end

    local step = self.scroll_step or 0
    local old_scroll = self.app.state.scroll[self.app:scroll_key()] or 0
    local new_scroll = math.max(0, math.min(old_scroll + direction * step, self.max_scroll or 0))
    if step <= 0 or new_scroll == old_scroll then
        return false
    end
    self.focus_pending = {
        list_group = target.list_group,
        list_index = next_index,
        focus_column = target.focus_column,
    }
    self.app.state.scroll[self.app:scroll_key()] = new_scroll
    self:refresh()
    return true
end

function AppView:_focus_first_content()
    local target = self:_find_focus_target(function(candidate)
        return candidate.focus_primary
    end)
    if not target then
        target = self:_find_focus_target(function(candidate)
        return candidate.focus_content
        end)
    end
    if not target then
        target = self:_find_focus_target(function(candidate)
            return candidate.focus_type ~= "tab"
        end)
    end
    return target and self:_set_focus(target.id) or false
end

function AppView:_focus_package_details_tab()
    local selected_tab = "details-tab:" .. tostring(self.app.state.details_tab or "readme")
    return self:_set_focus(selected_tab)
end

function AppView:_focus_package_details_body()
    if self:_focus_package_details_tab() then return true end
    local content = self:_find_focus_target(function(candidate)
        return candidate.id == "details-content"
    end)
    return content and self:_set_focus(content.id) or false
end

function AppView:_move_spatial_focus(target, dx, dy)
    if dx == 0 and dy == 0 then
        return false
    end
    local center_x = target.x + target.w / 2
    local center_y = target.y + target.h / 2
    local best, best_score
    for _i, candidate in ipairs(self.focus_targets or {}) do
        if candidate.id ~= target.id then
            local candidate_x = candidate.x + candidate.w / 2
            local candidate_y = candidate.y + candidate.h / 2
            local major, cross
            if dx ~= 0 then
                major = (candidate_x - center_x) * dx
                cross = math.abs(candidate_y - center_y)
            else
                major = (candidate_y - center_y) * dy
                cross = math.abs(candidate_x - center_x)
            end
            if major > 0 then
                local score = cross * 1000 + major
                if not best_score or score < best_score then
                    best, best_score = candidate, score
                end
            end
        end
    end
    return best and self:_set_focus(best.id) or false
end

function AppView:onZenPMFocusMove(args)
    local dx = args and args[1] or 0
    local dy = args and args[2] or 0
    local target = self:_focus_target(self.focus_key)
    if not target then
        if dx ~= 0 or dy < 0 then
            local tab = self:_active_tab_target()
            return tab and self:_set_focus(tab.id) or false
        end
        return self:_focus_first_content()
    end

    if target.focus_type == "tab" then
        if dx ~= 0 then
            local tabs = {}
            for _i, candidate in ipairs(self.focus_targets or {}) do
                if candidate.focus_type == "tab" then
                    table.insert(tabs, candidate)
                end
            end
            if #tabs == 0 then return false end
            local index = 1
            for i, candidate in ipairs(tabs) do
                if candidate.id == target.id then index = i break end
            end
            index = ((index - 1 + dx) % #tabs) + 1
            return self:_set_focus(tabs[index].id)
        end
        if dy < 0 then
            local banner = self:_find_focus_target(function(candidate)
                return candidate.focus_type == "queue_banner"
            end)
            if banner then
                return self:_set_focus(banner.id)
            end
            if self:_set_focus(self.last_content_focus_key) then
                return true
            end
            local last
            for _i, candidate in ipairs(self.focus_targets or {}) do
                if candidate.focus_content then
                    last = candidate
                end
            end
            return last and self:_set_focus(last.id) or false
        end
        return true
    end

    if target.focus_type == "scroll_content" and dy ~= 0 then
        if self:_scroll_list(dy) then
            return true
        end
        if target.id == "details-content" and dy < 0 and self:_focus_package_details_tab() then
            return true
        end
        return self:_move_spatial_focus(target, dx, dy)
    end

    if dx ~= 0 and target.list_group and target.list_index and target.focus_column then
        local desired_column = dx > 0 and "action" or "main"
        local sibling = self:_find_focus_target(function(candidate)
            return candidate.list_group == target.list_group
                and candidate.list_index == target.list_index
                and candidate.focus_column == desired_column
        end)
        return sibling and self:_set_focus(sibling.id) or true
    end

    if dy ~= 0 and target.list_group and target.list_index then
        if self:_move_package_focus(target, dy) then
            return true
        end
        if dy > 0 then
            if target.list_group == "package_details" and self:_focus_package_details_body() then
                return true
            end
            local queue_banner = self:_find_focus_target(function(candidate)
                return candidate.focus_type == "queue_banner"
            end)
            if queue_banner then
                return self:_set_focus(queue_banner.id)
            end
            local tab = self:_active_tab_target()
            return tab and self:_set_focus(tab.id) or false
        end
        return self:_move_spatial_focus(target, dx, dy)
    end
    return self:_move_spatial_focus(target, dx, dy)
end

function AppView:onZenPMFocusConfirm()
    local target = self:_focus_target(self.focus_key)
    if not target or type(target.callback) ~= "function" then
        return false
    end
    P.flash(target)
    target.callback()
    return true
end

function AppView:onZenPMBack()
    self.app:go_back()
    return true
end

function AppView:onZenPMShowActions()
    self.app:show_actions()
    return true
end

function AppView:getSize()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    return self.dimen
end

-- ---------------------------------------------------------------------------
-- Gestures
-- ---------------------------------------------------------------------------

function AppView:onTapZenPM(_i, ges)
    local x, y = ges.pos.x, ges.pos.y
    for i = #self.hitboxes, 1, -1 do
        local box = self.hitboxes[i]
        if P.contains(box, x, y) then
            P.flash(box)
            box.callback(x, y)
            return true
        end
    end
    if self:in_koreader_menu_zone(ges) then
        return self:show_koreader_menu(ges)
    end
    return true
end

function AppView:in_koreader_menu_zone(ges)
    local pos = ges and ges.pos
    return pos and self.koreader_menu_zone
        and P.contains(self.koreader_menu_zone, pos.x, pos.y)
        and pos.y < self.koreader_menu_zone.y + self.koreader_menu_zone.h
        and not (self.koreader_menu_tap_guard and P.contains(self.koreader_menu_tap_guard, pos.x, pos.y))
end

function AppView:show_koreader_menu(ges)
    local plugin = self.app and self.app.plugin
    local ui = plugin and plugin.ui
    local menu = ui and ui.menu
    if not menu then
        return false
    end
    local handler = ges.ges == "swipe" and "onSwipeShowMenu" or "onTapShowMenu"
    if menu[handler] then
        local ok = pcall(function()
            menu[handler](menu, ges)
        end)
        return ok
    elseif menu.onShowMenu then
        local ok = pcall(function()
            menu:onShowMenu()
        end)
        return ok
    end
    return false
end

function AppView:_scroll_list(steps, page_sized)
    local key = self.app:scroll_key()
    if steps > 0
        and self.package_details_featured_visible
        and not self.app.state.details_featured_expanded then
        self.app.state.details_featured_expanded = true
        self.app.state.scroll[key] = 0
        self:refresh()
        return true
    end
    local old = self.app.state.scroll[key] or 0
    local delta = self.scroll_page_step or self.scroll_step or math.floor(Screen:getHeight() * 0.45)
    local details_paged = self.app.state.page == "package_details"
        and self.app.state.details_tab ~= "patches"
        and self.app.state.details_tab ~= "iconpacks"
    if details_paged and self.list_bounds then
        delta = math.floor(self.list_bounds.h * 0.9)
    elseif page_sized and not self.scroll_page_step and self.list_bounds then
        delta = math.floor(self.list_bounds.h * 0.9)
    end
    local new = math.max(0, math.min(old + steps * delta, self.max_scroll or 0))
    if new == old then
        return false
    end
    self.app.state.scroll[key] = new
    self:refresh()
    return true
end

function AppView:onZenPMScroll(steps)
    self:_scroll_list(steps, true)
    return true
end

function AppView:onSwipeZenPM(_i, ges)
    -- A fast scrollbar drag can terminate as a swipe rather than pan_release.
    -- Finalize the in-progress drag with a clean GL16 repaint and consume the
    -- event, so it neither leaks a stuck drag flag nor double-scrolls via the
    -- paging logic below.
    if self._scroll_dragging then
        -- Don't re-apply ges.pos here: for a swipe, ges.pos is the gesture
        -- START, not the lift point. The pan events already moved the thumb to
        -- the latest position, so just finalize the current offset.
        self:_end_scroll_drag(nil)
        return true
    end
    local direction = ges.direction
    if direction == "south" and self:in_koreader_menu_zone(ges) then
        return self:show_koreader_menu(ges)
    end
    if direction == "east" and SWIPE_BACK_PAGES[self.app.state.page]
            and ges.pos.x <= self.dimen.w * SWIPE_BACK_EDGE_RATIO then
        self.app:go_back()
        return true
    end
    if direction ~= "north" and direction ~= "south" then
        return true
    end
    if self.list_bounds and not P.contains(self.list_bounds, ges.pos.x, ges.pos.y) then
        return true
    end
    self:_scroll_list(direction == "north" and 1 or -1)
    return true
end

-- Delay before the list re-renders once the thumb stops moving. The thumb
-- itself follows the finger every frame (cheap A2 paint of just the track);
-- only the expensive list-item render is debounced. Re-rendering the list on
-- every step queues competing GL16 waveforms that look jarring, so it is
-- deferred until the drag settles for this long.
local SCROLL_LIST_RENDER_DELAY = 0.18

-- Repaint the list region (scoping avoids flashing the header/nav). Re-runs
-- paintTo, which redraws the items at the current scroll offset. GL16 ("ui"),
-- not A2 ("fast"): the cards contain gray, which the 1-bit A2 waveform
-- corrupts into lingering square ghosts.
function AppView:_render_scroll_list()
    local region = self.scrollbar and self.scrollbar.region or self.dimen
    UIManager:setDirty(self, "ui", Geom:new(region))
end

function AppView:onPanZenPM(_j, ges)
    if ges.mousewheel_direction then
        self._mousewheel_handled = true
        if ges.direction == "north" then
            self:_scroll_list(1)
        elseif ges.direction == "south" then
            self:_scroll_list(-1)
        end
        return true
    end

    -- Only begin a drag inside the scrollbar touch zone. Consume other pans
    -- so they cannot activate KOReader's menu.
    if not self._scroll_dragging then
        local sb = self.scrollbar
        if not sb or sb.travel <= 0 or not P.contains(sb.zone, ges.pos.x, ges.pos.y) then
            return true
        end
        self._scroll_dragging = true
    end

    -- 1. Thumb follows the finger smoothly: paint just the track strip directly
    --    to Screen.bb and refresh each changed thumb footprint
    --    via setDirty(nil) — nil means "repaint no widgets", so the list items
    --    are left untouched. paint_drag_thumb returns only the small old/new
    --    thumb rects, never the span between, so no tall bar is refreshed.
    local rects = Scroll.paint_drag_thumb(self, ges.pos.y)
    if rects then
        for _i = 1, #rects do
            UIManager:setDirty(nil, Theme.has_color() and "ui" or "fast", Geom:new(rects[_i]))
        end
    end

    -- 2. List items are debounced: update the snapped model offset now, but
    --    defer the costly list render until the finger settles. Each move that
    --    advances the offset reschedules the trailing render.
    if Scroll.apply_y(self, ges.pos.y) then
        self._scroll_list_render = self._scroll_list_render or function()
            self:_render_scroll_list()
        end
        UIManager:unschedule(self._scroll_list_render)
        UIManager:scheduleIn(SCROLL_LIST_RENDER_DELAY, self._scroll_list_render)
    end
    return true
end

function AppView:onPanReleaseZenPM(_i, ges)
    if ges and ges.from_mousewheel then
        if self._mousewheel_handled then
            self._mousewheel_handled = false
            return true
        end
        local relative_y = ges.relative and ges.relative.y
        if relative_y and relative_y < 0 then
            self:_scroll_list(1)
        elseif relative_y and relative_y > 0 then
            self:_scroll_list(-1)
        end
        return true
    end
    if not self._scroll_dragging then
        return true
    end
    self:_end_scroll_drag(ges and ges.pos and ges.pos.y)
    return true
end

-- Finalize a scrollbar drag: drop the pending debounced render, commit the
-- final offset and do one immediate clean repaint of the list.
function AppView:_end_scroll_drag(pos_y)
    self._scroll_dragging = false
    if self._scroll_list_render then
        UIManager:unschedule(self._scroll_list_render)
    end
    if pos_y then
        Scroll.apply_y(self, pos_y)
    end
    self:refresh()
end

-- ---------------------------------------------------------------------------
-- Paint pipeline
-- ---------------------------------------------------------------------------

function AppView:refresh(full)
    UIManager:setDirty(self, full and "full" or "ui", self.dimen)
end

function AppView:_zen_status_refresh()
    if self._zen_status_dimen then
        UIManager:setDirty(self, "ui", self._zen_status_dimen)
    end
end

function AppView:onCloseWidget()
    self:_cancel_navbar_focus_hold()
    UIManager:setDirty("all", "flashui", self.dimen)
end

function AppView:onClose()
    self.app:close()
    return true
end

function AppView:_draw_progress_banner(bb, x, y, w, h, progress)
    self._progress_banner_rect = { x = x, y = y, w = w, h = h, cancellable = progress.cancellable }
    Nav.draw_progress_banner(self, bb, x, y, w, h, progress)
end

local function view_on_top(view)
    if type(UIManager.getTopmostVisibleWidget) == "function" then
        local ok, top = pcall(UIManager.getTopmostVisibleWidget, UIManager)
        if ok then return top == view end
    end
    local stack = UIManager._window_stack
    local top = type(stack) == "table" and stack[#stack]
    return top ~= nil and top.widget == view
end

-- Redraws only the progress banner, straight onto the screen like a
-- scrollbar drag, so the page and its images are not redrawn on each step.
-- A dialog over the view is left alone: the view is drawn again, banner
-- included, when it closes.
function AppView:repaint_progress_banner()
    local rect = self._progress_banner_rect
    local progress = self.app:package_progress_view()
    if not rect or not progress or rect.cancellable ~= progress.cancellable then
        -- The banner, or its cancel button and the hitbox under it, appears
        -- or goes, or the banner was not drawn yet: lay out again.
        return self:refresh()
    end
    if not view_on_top(self) then return end
    Nav.draw_progress_banner(self, Screen.bb, rect.x, rect.y, rect.w, rect.h, progress, true)
    UIManager:setDirty(nil, "ui", Geom:new(rect))
end

function AppView:paintTo(bb, x, y)
    Theme.update_accent()
    self._readme_visible_images = {}
    self.dithered = false
    self.hitboxes = {}
    self.focus_targets = {}
    self.list_bounds = nil
    self.scroll_step = nil
    self.scroll_page_step = nil
    self.scrollbar = nil
    self.koreader_menu_zone = nil
    self.koreader_menu_tap_guard = nil
    self.package_details_featured_visible = false
    local m = Theme.metrics()
    self.dimen = Geom:new{ x = x, y = y, w = m.screen_w, h = m.screen_h }
    P.rect(bb, x, y, m.screen_w, m.screen_h, Theme.bg)

    local content_top = y
    self._zen_status_dimen = nil
    local build_status_row = rawget(_G, "__ZENOS_BUILD_STATUS_ROW")
    if type(build_status_row) == "function" then
        local ok, status_row = pcall(build_status_row, m.screen_w)
        if ok and status_row and status_row.getSize and status_row.paintTo then
            local status_size = status_row:getSize()
            if status_size and status_size.h and status_size.h > 0 then
                status_row:paintTo(bb, x, content_top)
                self._zen_status_dimen = Geom:new{
                    x = x, y = content_top, w = m.screen_w, h = status_size.h,
                }
                content_top = content_top + status_size.h
            end
            if status_row.free then status_row:free() end
        end
    end
    content_top = Header.draw(self, bb, x, content_top, m.screen_w)
    self.koreader_menu_zone = Geom:new{ x = x, y = y, w = m.screen_w, h = math.floor(m.screen_h * 0.07) }
    -- The running queue's progress takes the queue banner's place. Unlike
    -- that banner it does not cover the page: the page ends above it.
    self._progress_banner_rect = nil
    local progress = type(self.app.package_progress_view) == "function" and self.app:package_progress_view() or nil
    local progress_h = progress and Nav.progress_banner_height() or 0
    if self.app.state.page == "queue" then
        local bottom = y + m.screen_h
        self:draw_content(bb, x, content_top, m.screen_w, bottom - progress_h - content_top)
        if progress then self:_draw_progress_banner(bb, x, bottom - progress_h, m.screen_w, progress_h, progress) end
        return
    end
    local nav_top = y + m.screen_h - m.nav_h - m.nav_bottom_margin
    local banner_h = not progress and self.app:queue_count() > 0 and Theme.scale(56) or 0
    local content_bottom = nav_top - progress_h
    self:draw_content(bb, x, content_top, m.screen_w, content_bottom - content_top)
    if progress then
        self:_draw_progress_banner(bb, x, nav_top - progress_h, m.screen_w, progress_h, progress)
    elseif banner_h > 0 then
        Nav.draw_queue_banner(self, bb, x, nav_top - banner_h, m.screen_w, banner_h)
    end
    Nav.draw(self, bb, x, nav_top, m.screen_w, m.nav_h)
    self.dithered = next(self._readme_visible_images) ~= nil
    if self.dithered and self.list_bounds then
        local region = Geom:new(self.list_bounds)
        -- Flash every frame containing an image after the regular refresh.
        UIManager:nextTick(function()
            if self.dithered then
                UIManager:setDirty(nil, "flashui", region, true)
            end
        end)
    end
end

-- Routes to the active page's content renderer, then draws the scrollbar and
-- clamps the stored scroll offset.
function AppView:draw_content(bb, x, y, w, h)
    if type(self.app.begin_package_image_render) == "function" then
        self.app:begin_package_image_render()
    end
    local state = self.app.state
    local page = state.page
    local scroll_key = self.app:scroll_key()
    local scroll = state.scroll[scroll_key] or 0
    local max_scroll = 0

    if state.loading then
        P.rect(bb, x, y, w, h, Theme.bg)
        P.text(bb, state.loading, x + Theme.scale(16), y + Theme.scale(10), w - Theme.scale(32), "default", { color = Theme.muted })
        Scroll.set_list_bounds(self, x, y, w, h, h)
        self.max_scroll = 0
        return
    end

    if state.error then
        Pages.error(self, bb, x, y, w, h, state.error)
        self.max_scroll = 0
        return
    end

    if page == "home" then
        max_scroll = Pages.featured(self, bb, x, y, w, h, scroll)
    elseif page == "search" then
        max_scroll = Pages.packages_page(self, bb, x, y, w, h, scroll, _("Discover"), "search", state.visible_packages, state.packages, state.filters.search)
    elseif page == "categories" then
        max_scroll = Pages.categories(self, bb, x, y, w, h, scroll)
    elseif page == "settings" then
        max_scroll = Pages.settings(self, bb, x, y, w, h, scroll)
    elseif page == "advanced_settings" then
        max_scroll = Pages.advanced_settings(self, bb, x, y, w, h, scroll)
    elseif page == "updates_settings" then
        max_scroll = Pages.updates_settings(self, bb, x, y, w, h, scroll)
    elseif page == "about_settings" then
        max_scroll = Pages.about_settings(self, bb, x, y, w, h, scroll)
    elseif page == "category_details" then
        local category = state.current_category or {}
        max_scroll = Pages.packages_page(self, bb, x, y, w, h, scroll, I18n.dynamic_or(category.label, _("Category")), "category", state.visible_packages, state.category_packages, state.filters.category)
    elseif page == "readerbackdrop_groups" then
        max_scroll = Pages.packages_page(self, bb, x, y, w, h, scroll, "", "readerbackdrop", state.visible_packages, state.readerbackdrop.groups.items, state.filters.readerbackdrop)
    elseif page == "installed" then
        max_scroll = Pages.packages_page(self, bb, x, y, w, h, scroll, _("Installed"), "installed", state.visible_packages, state.installed_packages, state.filters.installed)
    elseif page == "queue" then
        max_scroll = Pages.queue(self, bb, x, y, w, h, scroll)
    elseif page == "sources" then
        max_scroll = Pages.sources(self, bb, x, y, w, h, scroll)
    elseif page == "source_details" then
        max_scroll = Pages.source_details(self, bb, x, y, w, h, scroll)
    elseif page == "package_details" then
        max_scroll = Pages.package_details(self, bb, x, y, w, h, scroll)
    elseif page == "debug" then
        max_scroll = Pages.debug(self, bb, x, y, w, h, scroll)
    end

    Scroll.draw_scrollbar(self, bb, max_scroll, scroll)
    if scroll > max_scroll then
        state.scroll[scroll_key] = max_scroll
    end
    self.max_scroll = max_scroll
end

return AppView
