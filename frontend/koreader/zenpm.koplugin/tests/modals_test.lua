local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. root .. "/ui/?.lua;" .. package.path

local shown_dialog
local checkbox
local restart_requested

package.preload["ui/widget/buttondialog"] = function() return {} end
package.preload["ui/widget/checkbutton"] = function()
    return {
        new = function(_i, options)
            checkbox = options
            return options
        end,
    }
end
package.preload["ui/widget/confirmbox"] = function()
    return {
        new = function(_i, options)
            function options:addWidget(widget)
                self.checkbox = widget
            end
            function options:onCloseWidget() end
            return options
        end,
    }
end
package.preload["ui/font"] = function() return {} end
package.preload["ui/geometry"] = function() return {} end
package.preload["ui/widget/horizontalgroup"] = function() return {} end
package.preload["ui/widget/horizontalspan"] = function() return {} end
package.preload["ui/widget/iconwidget"] = function()
    return {
        new = function(_i, options)
            return options
        end,
    }
end
package.preload["ui/widget/infomessage"] = function() return {} end
package.preload["ui/widget/inputdialog"] = function()
    return {
        init = function(self) self.custom_icons_applied = false end,
        new = function(_i, options)
            options.input_text = options.input
            function options:onShowKeyboard() end
            function options:getInputText() return self.input_text end
            options.init = require("ui/widget/inputdialog").init
            return options
        end,
        onTap = function() end,
        onCloseWidget = function(self) self.base_closed = true end,
    }
end
package.preload["ui/widget/inputtext"] = function()
    local InputText = {}
    function InputText:extend(options)
        return setmetatable(options or {}, { __index = self })
    end
    function InputText:init() end
    function InputText:paintTo() end
    function InputText:onTapTextBox()
        return "input_tap"
    end
    function InputText:setText(text)
        self.text = text
    end
    return InputText
end
package.preload["ui/widget/container/leftcontainer"] = function() return {} end
package.preload["ui/widget/textwidget"] = function() return {} end
package.preload["ui/uimanager"] = function()
    return {
        show = function(_i, dialog) shown_dialog = dialog end,
        close = function(_i, dialog) dialog:onCloseWidget() end,
        nextTick = function(_i, callback) callback() end,
    }
end
package.preload["logger"] = function() return { info = function() end } end
package.preload["device"] = function()
    return {
        screen = {
            scaleBySize = function(_i, size) return size end,
        },
    }
end
package.preload["models"] = function()
    return {
        package_display_name = function(pkg) return pkg.name end,
    }
end
package.preload["ui/inline_icon_map"] = function()
    return {
        label = function(_i, text) return text end,
        apply_dialog = function(dialog) dialog.custom_icons_applied = true end,
    }
end
package.preload["ui/images"] = function()
    return {
        asset = function(name) return name end,
    }
end
package.preload["gettext"] = function() return function(value) return value end end

local Modals = require("ui/modals")
Modals.restart_koreader("Restart?", function(reopen_after_restart)
    restart_requested = reopen_after_restart
end)

assert(shown_dialog)
assert(checkbox == shown_dialog.checkbox)
assert(checkbox.text == "Open ZenPM after restart")
assert(checkbox.checked == false)
shown_dialog.ok_callback()
assert(restart_requested == false)
checkbox.checked = true
shown_dialog.ok_callback()
assert(restart_requested == true)

Modals.search("Search packages", "needle", "Search...", function() end)
assert(shown_dialog.title_bar_left_icon == nil)
assert(shown_dialog.inputtext_class)
assert(shown_dialog.buttons[1][1].zenpm_icon == "search" and shown_dialog.custom_icons_applied)
shown_dialog:init()
assert(shown_dialog.custom_icons_applied, "keyboard rebuilds must reapply custom icons")

local input = setmetatable({
    text = "needle",
    _frame_textwidget = { dimen = { x = 10, y = 20, w = 100, h = 24 } },
}, { __index = shown_dialog.inputtext_class })
assert(input:onTapTextBox(nil, { pos = { x = 90 } }))
assert(input.text == "")
assert(input:onTapTextBox(nil, { pos = { x = 20 } }) == "input_tap")

local cleared_search
Modals.search("Search packages", "needle", "Search...", function(text)
    cleared_search = text
end)
shown_dialog.input_text = ""
assert(shown_dialog:onCloseDialog())
assert(shown_dialog.base_closed)
assert(cleared_search == "")

local ignored_all = false
local ignored_version = false
Modals.ignore_updates({ name = "Package" }, function()
    ignored_all = true
end, function()
    ignored_version = true
end)
assert(shown_dialog.modal)
assert(shown_dialog.dismissable == true)
assert(shown_dialog.text == "Ignore updates for Package?")
assert(shown_dialog.ok_text == "Always ignore")
assert(shown_dialog.cancel_text == "Only this version")
shown_dialog:onClose()
assert(not ignored_version and not ignored_all)
shown_dialog.cancel_callback()
shown_dialog.ok_callback()
assert(ignored_version and ignored_all)

do
    for _i, name in ipairs({
        "ui/geometry", "ui/widget/horizontalgroup", "ui/widget/horizontalspan",
        "ui/widget/container/leftcontainer", "ui/widget/textwidget",
    }) do
        require(name).new = function(_j, options) return options end
    end
    require("ui/font").getFace = function() end
    require("ui/widget/buttondialog").new = function(_i, options)
        function options:addWidget() end
        function options:getAddedWidgetAvailableWidth() return 300 end
        function options:onCloseWidget() self.closed = true end
        return options
    end
    local reinstalled = false
    Modals.package_modify({ name = "Scriptlet" }, {
        title_icon = "packages.svg",
        reinstall = function()
            assert(shown_dialog.closed)
            reinstalled = true
        end,
    })
    assert(#shown_dialog.buttons == 1)
    assert(shown_dialog.buttons[1][1].text == "Reinstall")
    assert(shown_dialog.buttons[1][1].zenpm_icon == "refresh" and shown_dialog.custom_icons_applied)
    shown_dialog.buttons[1][1].callback()
    assert(reinstalled)
    Modals.package_modify({ name = "Package" }, { title_icon = "packages.svg" })
    assert(#shown_dialog.buttons == 0)
    Modals.actions("Actions", { { icon = "settings", text = "Settings", callback = function() end } })
    assert(shown_dialog.buttons[1][1].zenpm_icon == "settings" and shown_dialog.custom_icons_applied)
end

print("modals tests passed")
