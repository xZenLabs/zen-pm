local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. root .. "/ui/?.lua;" .. package.path

local has_keys = false
local has_keyboard = false
local has_dpad = false
local scheduled
local next_tick
local dirty
local header_y
local flashed
local accent_updates = 0
local color_screen = false
package.preload["device"] = function()
    return {
        hasKeys = function() return has_keys end,
        hasKeyboard = function() return has_keyboard end,
        hasDPad = function() return has_dpad end,
        screen = { getWidth = function() return 1 end, getHeight = function() return 1 end },
    }
end
package.preload["device/input"] = function()
    return { group = { Back = "Back", PgBack = "PgBack", PgFwd = "PgFwd" } }
end
package.preload["ui/geometry"] = function() return { new = function(_i, value) return value end } end
package.preload["ui/gesturerange"] = function() return { new = function(_i, value) return value end } end
package.preload["ui/widget/container/inputcontainer"] = function()
    return {
        extend = function(_i, value) return value end,
        onKeyPress = function() return false end,
        onKeyRepeat = function() return false end,
    }
end
package.preload["ui/uimanager"] = function()
    return {
        setDirty = function(_i, widget, mode, region, dither)
            dirty = { widget = widget, mode = mode, region = region, dither = dither }
        end,
        scheduleIn = function(_i, _j, callback) scheduled = callback end,
        nextTick = function(_i, callback)
            assert(next_tick == nil)
            next_tick = callback
        end,
        unschedule = function(_i, callback)
            if scheduled == callback then scheduled = nil end
        end,
    }
end
package.preload["ui/header"] = function()
    return { draw = function(_i, _j, _k, y) header_y = y return y end }
end
package.preload["i18n"] = function() return {} end
package.preload["ui/nav"] = function() return { draw = function() end } end
package.preload["ui/primitives"] = function()
    return {
        rect = function() end,
        flash = function(box) flashed = box end,
        contains = function(box, x, y)
            return x >= box.x and x <= box.x + box.w and y >= box.y and y <= box.y + box.h
        end,
    }
end
local rendered_advanced_settings = false
local rendered_updates_settings = false
local rendered_about_settings = false
local rendered_groups = false
package.preload["ui/pages"] = function()
    return {
        featured = function() return 0 end,
        packages_page = function(_i, _j, _k, _l, _m, _n, _o, _p, kind, visible)
            assert(kind == "readerbackdrop" and visible[1].id == "quote")
            rendered_groups = true
            return 0
        end,
        advanced_settings = function()
            rendered_advanced_settings = true
            return 0
        end,
        updates_settings = function()
            rendered_updates_settings = true
            return 0
        end,
        about_settings = function()
            rendered_about_settings = true
            return 0
        end,
    }
end
package.preload["ui/scroll"] = function()
    return {
        draw_scrollbar = function() end,
        paint_drag_thumb = function() return { { x = 80, y = 40, w = 10, h = 20 } } end,
        apply_y = function() return false end,
    }
end
package.preload["ui/theme"] = function()
    return {
        update_accent = function() accent_updates = accent_updates + 1 end,
        has_color = function() return color_screen end,
        metrics = function()
            return { screen_w = 100, screen_h = 200, nav_h = 20, nav_bottom_margin = 0 }
        end,
    }
end
package.preload["gettext"] = function() return function(value) return value end end

local AppView = require("ui/app_view")
assert(AppView.covers_fullscreen == true)
local closed = 0
local view = { app = { close = function() closed = closed + 1 end } }

local status_y
local status_freed = false
local content_y
_G.__ZENOS_BUILD_STATUS_ROW = function(width)
    assert(width == 100)
    return {
        getSize = function() return { h = 12 } end,
        paintTo = function(_i, _j, _k, y) status_y = y end,
        free = function() status_freed = true end,
    }
end
local paint_view = setmetatable({
    app = { state = { page = "home" }, queue_count = function() return 0 end },
    draw_content = function(_i, _j, _k, y) content_y = y end,
}, { __index = AppView })
AppView.paintTo(paint_view, {}, 3, 5)
assert(accent_updates == 1)
assert(status_y == 5)
assert(header_y == 17)
assert(content_y == 17)
assert(status_freed)
assert(paint_view._zen_status_dimen.h == 12)
assert(paint_view.koreader_menu_zone.y == 5)
assert(paint_view.koreader_menu_zone.h == 14)
AppView._zen_status_refresh(paint_view)
assert(dirty.widget == paint_view and dirty.mode == "ui")
assert(dirty.region == paint_view._zen_status_dimen)
_G.__ZENOS_BUILD_STATUS_ROW = nil

do
    local drag_view = { _scroll_dragging = true }
    for _i, has_color in ipairs({ false, true }) do
        color_screen = has_color
        assert(AppView.onPanZenPM(drag_view, nil, { pos = { x = 80, y = 60 } }))
        assert(dirty.widget == nil and dirty.mode == (has_color and "ui" or "fast"))
        assert(dirty.region.x == 80 and dirty.region.h == 20)
    end
    color_screen = false
end

local description_images
local description_bounds = { x = 10, y = 40, w = 80, h = 100 }
local description_view = setmetatable({
    app = { state = { page = "package_details" }, queue_count = function() return 0 end },
    dimen = { x = 0, y = 0, w = 100, h = 200 },
    draw_content = function(self)
        self._readme_visible_images = description_images
        self.list_bounds = description_bounds
    end,
}, { __index = AppView })
for _i, case in ipairs({
    { images = {}, flash = false },
    { images = { first = true }, flash = true },
    { images = { first = true }, flash = true },
    { images = { first = true, second = true }, flash = true },
    { images = { second = true }, flash = true },
    { images = {}, flash = false },
    { images = { first = true }, flash = true },
    { images = {}, flash = false },
}) do
    description_images = case.images
    AppView.refresh(description_view)
    local regular_refresh = dirty
    AppView.paintTo(description_view, {}, 0, 0)
    assert(description_view.dithered == (next(case.images) ~= nil))
    assert(dirty == regular_refresh and dirty.mode == "ui")
    if case.flash then
        assert(next_tick, "every description frame with a visible image must queue a flash")
        next_tick()
        next_tick = nil
        assert(dirty.widget == nil and dirty.mode == "flashui")
        assert(dirty.region == description_bounds and dirty.dither == true)
    else
        assert(next_tick == nil, "description frames without visible images must not flash")
    end
end

description_images = { delayed = true }
AppView.paintTo(description_view, {}, 0, 0)
local delayed_flash = assert(next_tick)
next_tick = nil
description_images = {}
dirty = nil
AppView.paintTo(description_view, {}, 0, 0)
delayed_flash()
assert(dirty == nil, "an image leaving before its queued flash must not flash")

AppView.draw_content({
    app = {
        state = { page = "advanced_settings", scroll = {} },
        scroll_key = function() return "advanced_settings" end,
    },
}, {}, 0, 0, 100, 100)
assert(rendered_advanced_settings)

AppView.draw_content({
    app = {
        state = { page = "updates_settings", scroll = {} },
        scroll_key = function() return "updates_settings" end,
    },
}, {}, 0, 0, 100, 100)
assert(rendered_updates_settings)

AppView.draw_content({
    app = {
        state = { page = "about_settings", scroll = {} },
        scroll_key = function() return "about_settings" end,
    },
}, {}, 0, 0, 100, 100)
assert(rendered_about_settings)

AppView.draw_content({
    app = {
        state = { page = "readerbackdrop_groups", scroll = {}, visible_packages = { { id = "quote" } },
            readerbackdrop = { groups = { kind = "tags", items = {} } }, filters = { readerbackdrop = "" } },
        scroll_key = function() return "readerbackdrop:tags" end,
    },
}, {}, 0, 0, 100, 100)
assert(rendered_groups)

has_keys = true
has_dpad = false
local key_view = setmetatable({}, { __index = AppView })
AppView.init(key_view)
assert(key_view.focus_enabled == true)
assert(key_view.key_events.ZenPMBack[1][1] == "Back")
assert(key_view.key_events.ZenPMShowActions[1][1] == "Menu")
assert(key_view.key_events.ZenPMFocusUp)
assert(key_view.key_events.ZenPMFocusConfirm)
has_keys = false
has_dpad = false

has_keyboard = true
local keyboard_view = setmetatable({}, { __index = AppView })
AppView.init(keyboard_view)
assert(keyboard_view.focus_enabled == true)
assert(keyboard_view.key_events.ZenPMFocusDown)
has_keyboard = false

assert(AppView.onClose(view) == true)
assert(closed == 1)

local hardware_actions = 0
local hardware_backs = 0
local hardware_view = {
    app = {
        go_back = function() hardware_backs = hardware_backs + 1 end,
        show_actions = function() hardware_actions = hardware_actions + 1 end,
    },
}
assert(AppView.onZenPMBack(hardware_view) == true)
assert(AppView.onZenPMShowActions(hardware_view) == true)
assert(hardware_backs == 1)
assert(hardware_actions == 1)

local status_gesture = { pos = { x = 50, y = 10 } }
local tapped = false
local tap_view
tap_view = setmetatable({ hitboxes = {
    { x = 10, y = 20, w = 80, h = 40, callback = function() error("covered hitbox must not fire") end },
    { x = 60, y = 30, w = 20, h = 20, callback = function(x, y)
        assert(flashed == tap_view.hitboxes[2], "flash the topmost control before its callback")
        assert(x == 70 and y == 40)
        tapped = true
    end },
} }, { __index = AppView })
assert(AppView.onTapZenPM(tap_view, nil, { pos = { x = 70, y = 40 } }))
assert(tapped)
flashed = nil
assert(AppView.onTapZenPM(tap_view, nil, { pos = { x = 0, y = 0 } }))
assert(flashed == nil, "empty taps must not flash")

assert(AppView.in_koreader_menu_zone(paint_view, status_gesture))
local menu_taps, menu_swipes = 0, 0
paint_view.app.plugin = { ui = { menu = {
    onTapShowMenu = function() menu_taps = menu_taps + 1 end,
    onSwipeShowMenu = function(_i, ges)
        assert(ges.ges == "swipe" and ges.direction == "south")
        menu_swipes = menu_swipes + 1
    end,
} } }
assert(AppView.onTapZenPM(paint_view, nil, { pos = { x = 50, y = 18 } }))
assert(AppView.onTapZenPM(paint_view, nil, { pos = { x = 50, y = 19 } }))
assert(menu_taps == 1)
paint_view.list_bounds = { x = 0, y = 40, w = 100, h = 100 }
local swipe_steps = 0
paint_view._scroll_list = function(_i, steps) swipe_steps = swipe_steps + steps end
for _i, y in ipairs({ 5, 10, 18 }) do
    assert(AppView.onSwipeZenPM(paint_view, nil, { ges = "swipe", direction = "south", pos = { x = 50, y = y } }))
end
assert(menu_swipes == 3 and menu_taps == 1 and swipe_steps == 0)
for _i, y in ipairs({ 4, 19 }) do
    assert(AppView.onSwipeZenPM(paint_view, nil, { ges = "swipe", direction = "south", pos = { x = 50, y = y } }))
end
for _i, direction in ipairs({ "north", "east", "west" }) do
    assert(AppView.onSwipeZenPM(paint_view, nil, { ges = "swipe", direction = direction, pos = status_gesture.pos }))
end
assert(menu_swipes == 3 and swipe_steps == 0)
assert(AppView.onSwipeZenPM(paint_view, nil, { ges = "swipe", direction = "south", pos = { x = 50, y = 60 } }))
assert(swipe_steps == -1)
assert(AppView.onSwipeZenPM(paint_view, nil, { ges = "swipe", direction = "north", pos = { x = 50, y = 60 } }))
assert(swipe_steps == 0)
assert(AppView.onPanZenPM(paint_view, nil, status_gesture))
assert(AppView.onPanReleaseZenPM(paint_view, nil, status_gesture))
paint_view._scroll_dragging = true
assert(AppView.onSwipeZenPM(paint_view, nil, { ges = "swipe", direction = "south", pos = status_gesture.pos }))
assert(paint_view._scroll_dragging == false)
assert(menu_swipes == 3 and menu_taps == 1 and swipe_steps == 0)
do
    local backs, scrolls = 0, 0
    local back_view = setmetatable({
        app = { state = { page = "advanced_settings" }, go_back = function() backs = backs + 1 end },
        dimen = { x = 0, y = 0, w = 100, h = 200 },
        _scroll_list = function() scrolls = scrolls + 1 end,
    }, { __index = AppView })
    local function swipe(direction, x)
        assert(AppView.onSwipeZenPM(back_view, nil, { ges = "swipe", direction = direction, pos = { x = x, y = 60 } }))
    end
    for _i, page in ipairs({ "advanced_settings", "updates_settings", "about_settings" }) do
        back_view.app.state.page = page
        swipe("east", 33)
    end
    assert(backs == 3, "an east swipe from the left third leaves a settings subpage")
    swipe("east", 34)
    swipe("west", 10)
    for _i, page in ipairs({ "settings", "home", "package_details" }) do
        back_view.app.state.page = page
        swipe("east", 10)
    end
    assert(backs == 3 and scrolls == 0, "other swipes and pages must not go back")
    back_view.app.state.page = "about_settings"
    back_view._scroll_dragging = true
    back_view._end_scroll_drag = function(self) self._scroll_dragging = false end
    swipe("east", 10)
    assert(backs == 3, "a scrollbar drag ending as a swipe must not go back")
end
local menu_tap_view = {
    koreader_menu_zone = { x = 0, y = 0, w = 100, h = 50 },
    koreader_menu_tap_guard = { x = 70, y = 0, w = 30, h = 50 },
}
setmetatable(menu_tap_view, { __index = AppView })
assert(AppView.in_koreader_menu_zone(menu_tap_view, { pos = { x = 60, y = 20 } }))
assert(not AppView.in_koreader_menu_zone(menu_tap_view, { pos = { x = 80, y = 20 } }))

local refreshes = 0
local details_view = {
    app = {
        state = {
            details_featured_expanded = false,
            scroll = { ["package:demo:readme"] = 0 },
        },
        scroll_key = function() return "package:demo:readme" end,
    },
    package_details_featured_visible = true,
    scroll_step = 10,
    scroll_page_step = 40,
    max_scroll = 100,
    refresh = function() refreshes = refreshes + 1 end,
}

assert(AppView._scroll_list(details_view, 1) == true)
assert(details_view.app.state.details_featured_expanded)
assert(details_view.app.state.scroll["package:demo:readme"] == 0)
assert(refreshes == 1)
assert(AppView._scroll_list(details_view, 1) == true)
assert(details_view.app.state.scroll["package:demo:readme"] == 40)

local load_more_calls = 0
local bottom_view = {
    app = {
        state = { scroll = { packages = 10 } },
        scroll_key = function() return "packages" end,
        load_more_readerbackdrop = function()
            load_more_calls = load_more_calls + 1
            return true
        end,
    },
    scroll_step = 10,
    max_scroll = 10,
}
assert(AppView._scroll_list(bottom_view, 1) == false)
assert(load_more_calls == 0)

local focus_refreshes = 0
local focused = {}
local focus_view = {
    app = {
        state = { active_tab = "search", scroll = { packages = 0 } },
        scroll_key = function() return "packages" end,
    },
    focus_targets = {
        { id = "package:one", x = 0, y = 10, w = 80, h = 10, focus_type = "package", focus_column = "main", focus_content = true, list_group = "search", list_index = 1, list_count = 2 },
        { id = "package-action:one", x = 80, y = 10, w = 20, h = 10, focus_type = "package_action", focus_column = "action", focus_content = true, list_group = "search", list_index = 1, list_count = 2, callback = function() focused.action = true end },
        { id = "package:two", x = 0, y = 30, w = 80, h = 10, focus_type = "package", focus_column = "main", focus_content = true, list_group = "search", list_index = 2, list_count = 2 },
        { id = "package-action:two", x = 80, y = 30, w = 20, h = 10, focus_type = "package_action", focus_column = "action", focus_content = true, list_group = "search", list_index = 2, list_count = 2 },
        { id = "tab:search", x = 0, y = 50, w = 40, h = 10, focus_type = "tab", callback = function() focused.tab = true end },
        { id = "tab:installed", x = 40, y = 50, w = 40, h = 10, focus_type = "tab" },
    },
    refresh = function() focus_refreshes = focus_refreshes + 1 end,
}
setmetatable(focus_view, { __index = AppView })

assert(AppView.onZenPMFocusMove(focus_view, { 0, 1 }) == true)
assert(focus_view.focus_key == "package:one")
assert(AppView.onZenPMFocusMove(focus_view, { 1, 0 }) == true)
assert(focus_view.focus_key == "package-action:one")
assert(AppView.onZenPMFocusConfirm(focus_view) == true)
assert(focused.action == true)
assert(flashed == focus_view.focus_targets[2], "keyboard activation must flash its control")
assert(AppView.onZenPMFocusMove(focus_view, { 0, 1 }) == true)
assert(focus_view.focus_key == "package-action:two")
assert(AppView.onZenPMFocusMove(focus_view, { 0, 1 }) == true)
assert(focus_view.focus_key == "tab:search")
assert(AppView.onZenPMFocusMove(focus_view, { 1, 0 }) == true)
assert(focus_view.focus_key == "tab:installed")
assert(AppView.onZenPMFocusMove(focus_view, { -1, 0 }) == true)
assert(focus_view.focus_key == "tab:search")
assert(AppView.onZenPMFocusConfirm(focus_view) == true)
assert(focused.tab == true)
assert(focus_refreshes >= 6)

local scrolling_focus = {
    app = {
        state = { active_tab = "search", scroll = { packages = 0 } },
        scroll_key = function() return "packages" end,
    },
    focus_key = "package:one",
    focus_targets = {
        { id = "package:one", x = 0, y = 0, w = 1, h = 1, focus_type = "package", focus_column = "main", focus_content = true, list_group = "search", list_index = 1, list_count = 2 },
    },
    scroll_step = 10,
    max_scroll = 10,
    refresh = function() end,
}
setmetatable(scrolling_focus, { __index = AppView })
assert(AppView.onZenPMFocusMove(scrolling_focus, { 0, 1 }) == true)
assert(scrolling_focus.app.state.scroll.packages == 10)
assert(scrolling_focus.focus_pending.list_index == 2)

local detail_refreshes = 0
local details_focus = {
    app = {
        state = { page = "package_details", active_tab = "search", details_tab = "readme", scroll = { details = 0 } },
        scroll_key = function() return "details" end,
    },
    focus_key = "package:details",
    focus_targets = {
        { id = "back", x = 0, y = 0, w = 10, h = 10, focus_type = "control" },
        { id = "package:details", x = 0, y = 10, w = 100, h = 10, focus_type = "package", focus_column = "main", focus_content = true, list_group = "package_details", list_index = 1, list_count = 1 },
        { id = "details-tab:readme", x = 0, y = 20, w = 40, h = 10, focus_type = "details_tab" },
        { id = "details-tab:release_notes", x = 50, y = 20, w = 40, h = 10, focus_type = "details_tab" },
        { id = "details-content", x = 0, y = 40, w = 100, h = 40, focus_type = "scroll_content", focus_content = true },
    },
    scroll_step = 10,
    list_bounds = { x = 0, y = 40, w = 100, h = 40 },
    max_scroll = 100,
    refresh = function() detail_refreshes = detail_refreshes + 1 end,
}
setmetatable(details_focus, { __index = AppView })
details_focus.focus_targets[4].callback = function()
    details_focus.app.state.details_tab = "release_notes"
end
assert(AppView.onZenPMFocusMove(details_focus, { 0, 1 }) == true)
assert(details_focus.focus_key == "details-tab:readme")
assert(AppView.onZenPMFocusMove(details_focus, { 1, 0 }) == true)
assert(details_focus.focus_key == "details-tab:release_notes")
assert(AppView.onZenPMFocusConfirm(details_focus) == true)
assert(AppView.onZenPMFocusMove(details_focus, { 0, 1 }) == true)
assert(details_focus.focus_key == "details-content")
assert(AppView.onZenPMFocusMove(details_focus, { 0, 1 }) == true)
assert(details_focus.app.state.scroll.details == 36)
assert(AppView.onZenPMFocusMove(details_focus, { 0, -1 }) == true)
assert(details_focus.app.state.scroll.details == 0)
assert(AppView.onZenPMScroll(details_focus, 1) == true)
assert(details_focus.app.state.scroll.details == 36)
details_focus.app.state.scroll.details = 0
assert(AppView.onZenPMFocusMove(details_focus, { 0, -1 }) == true)
assert(details_focus.focus_key == "details-tab:release_notes")
assert(detail_refreshes >= 5)

local controls = {}
local controls_focus = {
    app = { state = { active_tab = "search", scroll = {} } },
    focus_key = "back",
    focus_targets = {
        { id = "back", x = 0, y = 0, w = 20, h = 10, focus_type = "control" },
        { id = "actions", x = 80, y = 0, w = 20, h = 10, focus_type = "control", callback = function() controls.actions = true end },
        { id = "sort:search", x = 0, y = 20, w = 30, h = 10, focus_type = "control", callback = function() controls.sort = true end },
    },
    refresh = function() end,
}
setmetatable(controls_focus, { __index = AppView })
assert(AppView.onZenPMFocusMove(controls_focus, { 1, 0 }) == true)
assert(controls_focus.focus_key == "actions")
assert(AppView.onZenPMFocusConfirm(controls_focus) == true)
assert(controls.actions == true)
assert(AppView.onZenPMFocusMove(controls_focus, { 0, 1 }) == true)
assert(controls_focus.focus_key == "sort:search")
assert(AppView.onZenPMFocusConfirm(controls_focus) == true)
assert(controls.sort == true)

local queue_controls = {}
local queue_focus = {
    app = {
        state = { active_tab = "search", scroll = { queue = 0 } },
        scroll_key = function() return "queue" end,
    },
    focus_key = "queue-entry:one",
    focus_targets = {
        { id = "back", x = 0, y = 0, w = 20, h = 10, focus_type = "control", callback = function() queue_controls.back = true end },
        { id = "clear-queue", x = 0, y = 20, w = 40, h = 10, focus_type = "control", callback = function() queue_controls.clear = true end },
        { id = "confirm-queue", x = 60, y = 20, w = 40, h = 10, focus_type = "control", callback = function() queue_controls.confirm = true end },
        { id = "queue-entry:one", x = 0, y = 40, w = 100, h = 10, focus_type = "queue_entry", focus_column = "main", focus_content = true, list_group = "queue", list_index = 1, list_count = 1 },
    },
    refresh = function() end,
}
setmetatable(queue_focus, { __index = AppView })
assert(AppView.onZenPMFocusMove(queue_focus, { 0, -1 }) == true)
assert(queue_focus.focus_key == "clear-queue")
assert(AppView.onZenPMFocusConfirm(queue_focus) == true)
assert(queue_controls.clear == true)
assert(AppView.onZenPMFocusMove(queue_focus, { 1, 0 }) == true)
assert(queue_focus.focus_key == "confirm-queue")
assert(AppView.onZenPMFocusConfirm(queue_focus) == true)
assert(queue_controls.confirm == true)
assert(AppView.onZenPMFocusMove(queue_focus, { -1, 0 }) == true)
assert(queue_focus.focus_key == "clear-queue")
assert(AppView.onZenPMFocusMove(queue_focus, { 0, -1 }) == true)
assert(queue_focus.focus_key == "back")
assert(AppView.onZenPMFocusConfirm(queue_focus) == true)
assert(queue_controls.back == true)

local queue_banner = {}
local banner_focus = {
    app = {
        state = { active_tab = "search", scroll = { packages = 0 } },
        scroll_key = function() return "packages" end,
    },
    focus_key = "package:one",
    focus_targets = {
        { id = "package:one", x = 0, y = 0, w = 100, h = 10, focus_type = "package", focus_column = "main", focus_content = true, list_group = "search", list_index = 1, list_count = 1 },
        { id = "queue-banner", x = 0, y = 20, w = 100, h = 10, focus_type = "queue_banner", callback = function() queue_banner.opened = true end },
        { id = "tab:search", x = 0, y = 40, w = 100, h = 10, focus_type = "tab" },
    },
    refresh = function() end,
}
setmetatable(banner_focus, { __index = AppView })
assert(AppView.onZenPMFocusMove(banner_focus, { 0, 1 }) == true)
assert(banner_focus.focus_key == "queue-banner")
assert(AppView.onZenPMFocusConfirm(banner_focus) == true)
assert(queue_banner.opened == true)
assert(AppView.onZenPMFocusMove(banner_focus, { 0, 1 }) == true)
assert(banner_focus.focus_key == "tab:search")

local hold_focus = {
    focus_enabled = true,
    app = { state = { active_tab = "search" } },
    focus_key = "package:one",
    focus_targets = {
        { id = "package:one", x = 0, y = 0, w = 100, h = 10, focus_type = "package", focus_content = true },
        { id = "queue-banner", x = 0, y = 20, w = 100, h = 10, focus_type = "queue_banner" },
        { id = "tab:search", x = 0, y = 40, w = 100, h = 10, focus_type = "tab" },
    },
    refresh = function() end,
}
setmetatable(hold_focus, { __index = AppView })
local function key(name)
    return {
        match = function(_i, sequence)
            assert(type(sequence) == "table")
            return sequence[1] == name
        end,
    }
end
assert(AppView.onKeyPress(hold_focus, key("Down")) == false)
assert(scheduled)
assert(AppView.onKeyRepeat(hold_focus, key("Down")) == true)
AppView.onKeyRelease(hold_focus, key("Down"))
assert(scheduled == nil)
assert(AppView.onKeyPress(hold_focus, "Down") == false)
scheduled()
assert(hold_focus.focus_key == "tab:search")
assert(AppView.onZenPMFocusMove(hold_focus, { 0, -1 }) == true)
assert(hold_focus.focus_key == "queue-banner")
assert(AppView.onZenPMFocusMove(hold_focus, { 0, -1 }) == true)
assert(hold_focus.focus_key == "package:one")

-- The queue's progress replaces the queue banner, the page ends above it,
-- and a step redraws just the banner unless a dialog is on top.
do
    local Nav = require("ui/nav")
    local UIManager = require("ui/uimanager")
    local Screen = require("device").screen
    Screen.bb = { screen = true }
    local drawn = {}
    Nav.progress_banner_height = function() return 30 end
    Nav.draw_progress_banner = function(_view, bb, x, y, w, h, progress, repaint)
        table.insert(drawn, { bb = bb, x = x, y = y, w = w, h = h, title = progress.title, repaint = repaint })
    end
    Nav.draw_queue_banner = function() error("the progress banner replaces the queue banner") end
    local progress = { title = "Installing A", detail = "Downloading", key = "1" }
    local content_h
    local refreshed = 0
    local banner_view = setmetatable({
        app = {
            state = { page = "installed" },
            queue_count = function() return 2 end,
            package_progress_view = function() return progress end,
        },
        draw_content = function(_i, _j, _k, _y, _w, h) content_h = h end,
        refresh = function() refreshed = refreshed + 1 end,
    }, { __index = AppView })
    AppView.paintTo(banner_view, {}, 0, 0)
    -- Screen 200 high, nav 20 at y 180, banner 30 above it at y 150.
    assert(#drawn == 1 and drawn[1].y == 150 and drawn[1].h == 30 and not drawn[1].repaint)
    assert(content_h == 150, "the page ends above the banner")
    assert(banner_view._progress_banner_rect.y == 150)

    UIManager.getTopmostVisibleWidget = function() return banner_view end
    dirty = nil
    AppView.repaint_progress_banner(banner_view)
    assert(#drawn == 2 and drawn[2].bb == Screen.bb and drawn[2].repaint)
    assert(dirty.widget == nil and dirty.mode == "ui" and dirty.region.y == 150)

    UIManager.getTopmostVisibleWidget = function() return { dialog = true } end
    dirty = nil
    AppView.repaint_progress_banner(banner_view)
    assert(#drawn == 2 and dirty == nil, "a dialog on top is not painted over")

    -- The cancel button appearing or going lays the page out again, so its
    -- hitbox follows it.
    UIManager.getTopmostVisibleWidget = function() return banner_view end
    progress = { title = "Installing A", detail = "Downloading", key = "1|x", cancellable = true }
    AppView.repaint_progress_banner(banner_view)
    assert(refreshed == 1 and #drawn == 2)
    AppView.paintTo(banner_view, {}, 0, 0)
    assert(banner_view._progress_banner_rect.cancellable)
    AppView.repaint_progress_banner(banner_view)
    assert(refreshed == 1 and drawn[#drawn].repaint)
    progress = { title = "Installing A", detail = "Cancelling...", key = "3" }
    AppView.repaint_progress_banner(banner_view)
    assert(refreshed == 2)
    refreshed = 0

    -- The banner going away lays the page out again.
    progress = nil
    AppView.repaint_progress_banner(banner_view)
    assert(refreshed == 1)

    -- On the queue page the banner sits at the bottom of the screen.
    progress = { title = "Queue 1/2: Installing A", detail = "", key = "2" }
    banner_view.app.state.page = "queue"
    AppView.paintTo(banner_view, {}, 0, 0)
    assert(drawn[#drawn].y == 170 and content_h == 170 - header_y)
    UIManager.getTopmostVisibleWidget = nil
    Nav.progress_banner_height, Nav.draw_progress_banner, Nav.draw_queue_banner = nil, nil, nil
end

print("app view tests passed")
