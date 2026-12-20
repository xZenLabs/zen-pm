local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. package.path

local uploaded_logs = {}
local submitted_reports = {}
local submitting_repainted = false
local submitting_ticks = 0
local confirmation
local debug_calls = {}
local restarted = false
local flushed = false
local failure_message
package.preload["device"] = function() return { model = "Test device" } end
package.preload["dbg"] = function()
    return {
        turnOn = function() table.insert(debug_calls, "on") end,
        setVerbose = function(_i, enabled) table.insert(debug_calls, enabled and "verbose" or "quiet") end,
    }
end
package.preload["datastorage"] = function()
    return {
        getDataDir = function() return "/tmp/zenpm-bugreporter-test" end,
    }
end
package.preload["ui/modals"] = function()
    return {
        close_status = function() end,
        confirm = function(message, button, callback)
            confirmation = { message = message, button = button, callback = callback }
        end,
        notice = function() end,
        info = function(message) failure_message = message end,
        status = function(message)
            assert(message == "Submitting report…")
            submitting_repainted = false
            submitting_ticks = 0
        end,
    }
end
package.preload["ui/uimanager"] = function()
    return {
        forceRePaint = function() submitting_repainted = true end,
        nextTick = function(_i, callback)
            submitting_ticks = submitting_ticks + 1
            callback()
        end,
    }
end
package.preload["gettext"] = function() return function(value) return value end end

local Reporter = require("bugreporter")
local original_open = io.open
io.open = function(path, mode)
    if path == "/tmp/zenpm-bugreporter-test/ZenPM.log" then
        return {
            seek = function(_i, whence, offset)
                if whence == "end" then return 1024 * 1024 end
                assert(whence == "set" and offset == 1024 * 1024 - 64 * 1024)
                return offset
            end,
            read = function(_i, max_bytes)
                assert(max_bytes == 64 * 1024)
                return "ZenPM log"
            end,
            close = function() end,
        }
    end
    if path == "/tmp/zenpm-bugreporter-test/crash.log" then
        return {
            seek = function() return 50 end,
            read = function(_i, read_mode)
                assert(read_mode == 64 * 1024)
                return "crash first\ndhcpd lease renewal\ncrash last\nDHCpd startup"
            end,
            close = function() end,
        }
    end
    return original_open(path, mode)
end
local app = {
    client = {
        get_log = function()
            error("should read the bounded log directly")
        end,
        request = function(_i, method, url, body)
            assert(method == "POST")
            assert(submitting_repainted)
            assert(submitting_ticks == 2)
            if url:find("/upload", 1, true) then
                table.insert(uploaded_logs, body.log)
            else
                table.insert(submitted_reports, body)
            end
            return true, { url = "https://example.test/report" }
        end,
    },
    daemon = {
        is_android = function() return false end,
        state_home = function() return "/tmp/zenpm-bugreporter-test" end,
        koreader_root = function() return nil end,
        plugin_version = function() return "test" end,
    },
    platform = function() return "test" end,
    state = { beta_updates = false },
    version = "test",
    restart_koreader = function() restarted = true end,
}

local settings = { debug = true, debug_verbose = false }
_G.G_reader_settings = {
    isTrue = function(_i, key) return settings[key] == true end,
    saveSetting = function(_i, key, value) settings[key] = value end,
    flush = function() flushed = true end,
}
Reporter:show(app)
assert(confirmation.message:find("Debug logging must be enabled", 1, true))
assert(confirmation.button == "Restart now")
assert(not restarted)
confirmation.callback()
assert(settings.debug and settings.debug_verbose)
assert(debug_calls[1] == "on" and debug_calls[2] == "verbose")
assert(flushed and restarted)

local asked_title = false
Reporter.ask_title = function() asked_title = true end
Reporter:show(app)
assert(confirmation.message:find("public GitHub issue", 1, true))
confirmation.callback()
assert(asked_title)

Reporter:submit(app, "report", "", "")
assert(uploaded_logs[1] == "[...truncated]\nZenPM log")
assert(uploaded_logs[2] == "crash first\ncrash last\n")
assert(#submitted_reports[1].labels == 1)
assert(submitted_reports[1].labels[1] == "bug")

app.state.beta_updates = true
Reporter:submit(app, "beta report", "", "")

assert(#submitted_reports[2].labels == 2)
assert(submitted_reports[2].labels[1] == "bug")
assert(submitted_reports[2].labels[2] == "beta")

app.client.request = function(_i, _method, url, body)
    if url:find("/upload", 1, true) then error("upload timeout") end
    assert(body.body:find("ZenPM log", 1, true))
    error("submission timeout")
end
Reporter:submit(app, "offline report", "", "")
io.open = original_open
assert(failure_message:find("submission timeout", 1, true))
assert(failure_message:find("https://github.com/xZenLabs/zen-pm/issues", 1, true))
print("bug reporter tests passed")
