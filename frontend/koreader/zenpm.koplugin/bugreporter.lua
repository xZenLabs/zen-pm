local Device = require("device")
local Modals = require("ui/modals")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local PROXY_URL = "https://zen-pm-reporter.misty-mud-afb2.workers.dev/"
local UPLOAD_URL = PROXY_URL .. "upload"
local ISSUES_URL = "https://github.com/xZenLabs/zen-pm/issues"
local MAX_LOG_BYTES = 64 * 1024
local MAX_INLINE_LOG = 60000
local MAX_TITLE = 500
local MAX_BODY = 65536
local REPORT_TIMEOUT = { block = 10, total = 30 }

local Reporter = {}
-- Only KOReader's Android device loads it: a require elsewhere is a slow failed search.
local android = package.loaded["android"]
local ok_android = android ~= nil

local function show_input_dialog(dialog)
    UIManager:show(dialog)
    if not ok_android then
        dialog:onShowKeyboard()
    end
end

local function truncate_utf8_bytes(text, max_bytes, suffix)
    suffix = suffix or ""
    if #text <= max_bytes then return text end
    local keep = max_bytes - #suffix
    while keep > 0 and text:byte(keep + 1) >= 0x80 and text:byte(keep + 1) <= 0xBF do
        keep = keep - 1
    end
    return text:sub(1, keep) .. suffix
end

local function log_url(response)
    if type(response) == "table" then
        return type(response.url) == "string" and response.url or nil
    end
    return tostring(response or ""):match('"url"%s*:%s*"([^"]+)"')
end

local function koreader_version()
    local ok, version = pcall(require, "version")
    if ok and type(version) == "string" and version ~= "" then
        return version
    end
    if ok and type(version) == "table" then
        return version.version or version.short or version.git or "unknown"
    end
    return rawget(_G, "KOREADER_VERSION") or "unknown"
end

local function device_name()
    return Device.model or Device.model_name or Device.device_model or Device.name or "unknown"
end

local function read_log_tail(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local size = file:seek("end")
    local start = size and math.max(0, size - MAX_LOG_BYTES) or 0
    file:seek("set", start)
    local contents = file:read(MAX_LOG_BYTES) or ""
    file:close()
    if start > 0 then
        contents = "[...truncated]\n" .. contents:gsub("^[\128-\191]+", "")
    end
    return contents
end

local function koreader_crash_log(app)
    if ok_android and type(android.dumpLogs) == "function" then
        pcall(android.dumpLogs)
    end
    local ok_datastorage, DataStorage = pcall(require, "datastorage")
    local data_dir = ok_datastorage and DataStorage:getDataDir() or nil
    if type(data_dir) == "string" and data_dir ~= "" then
        local contents = read_log_tail(data_dir .. "/crash.log")
        if contents then return contents end
    end
    local root = app.daemon:koreader_root()
    if type(root) ~= "string" or root == "" then return "" end
    return read_log_tail(root .. "/crash.log") or ""
end

local function android_companion_log(app)
    if not app.daemon:is_android() then return "" end
    return read_log_tail(app.daemon:state_home() .. "/android-companion.log") or ""
end

local function without_dhcpd_lines(log)
    return (log:gsub("[^\n]+\n?", function(line)
        if line:lower():find("dhcpd", 1, true) then return "" end
        return line
    end))
end

local function issue_body(description, app, username, uploaded_zenpm_log_url, uploaded_crash_log_url, inline_zenpm_log, inline_crash_log)
    local parts = {
        "**Describe the bug**",
        description ~= "" and description or "_No description provided._",
        "",
        "**Environment**",
        "- ZenPM: " .. tostring(app.version or app.daemon:plugin_version() or "unknown"),
        "- KOReader: " .. tostring(koreader_version()),
        "- Device: " .. tostring(device_name()),
        "- Platform: " .. tostring(app:platform()),
        "",
    }
    table.insert(parts, "**Logs:**")
    if uploaded_zenpm_log_url then
        table.insert(parts, "- [zenpm.log](" .. uploaded_zenpm_log_url .. ")")
    else
        table.insert(parts, "<details>")
        table.insert(parts, "<summary>zenpm.log</summary>")
        table.insert(parts, "")
        table.insert(parts, "```")
        table.insert(parts, inline_zenpm_log)
        table.insert(parts, "```")
        table.insert(parts, "</details>")
    end
    if inline_crash_log ~= "" then
        if uploaded_crash_log_url then
            table.insert(parts, "- [crash.log](" .. uploaded_crash_log_url .. ")")
        else
            table.insert(parts, "<details>")
            table.insert(parts, "<summary>crash.log</summary>")
            table.insert(parts, "")
            table.insert(parts, "```")
            table.insert(parts, inline_crash_log)
            table.insert(parts, "```")
            table.insert(parts, "</details>")
        end
    end
    if username ~= "" then
        table.insert(parts, "")
        table.insert(parts, "**Reported by:** @" .. username)
    end
    table.insert(parts, "")
    table.insert(parts, "_Submitted via the ZenPM in-app bug reporter._")
    return table.concat(parts, "\n")
end

local function check_network()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    return not (ok and NetworkMgr and type(NetworkMgr.isOnline) == "function" and not NetworkMgr:isOnline())
end

function Reporter:show(app)
    if not (G_reader_settings:isTrue("debug") and G_reader_settings:isTrue("debug_verbose")) then
        return Modals.confirm(
            _("Debug logging must be enabled to submit bug reports.") .. "\n\n"
                .. _("Enabling debug logging requires a restart. Please reproduce the issue, then submit the report."),
            _("Restart now"),
            function()
                local dbg = require("dbg")
                G_reader_settings:saveSetting("debug", true)
                G_reader_settings:saveSetting("debug_verbose", true)
                dbg:turnOn()
                dbg:setVerbose(true)
                G_reader_settings:flush()
                app:restart_koreader()
            end
        )
    end
    if not check_network() then
        return Modals.info(_("No network connection. Please connect to Wi-Fi and try again."))
    end
    Modals.confirm(
        _("ZenPM.log and KOReader's crash.log (if present) will be attached to a public GitHub issue. They may contain package names, repository URLs, and file paths.") .. "\n\n" .. _("Continue?"),
        _("Continue"),
        function()
            self:ask_title(app)
        end
    )
end

function Reporter:ask_title(app)
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = _("Bug report title"),
        description = _("A short summary of what went wrong"),
        input_hint = _("Brief description of the bug"),
        keyboard_visible = not ok_android,
        buttons = {{
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
            {
                text = _("Next"),
                is_enter_default = true,
                callback = function()
                    local title = (dialog:getInputText() or ""):match("^%s*(.-)%s*$")
                    if title == "" then return end
                    UIManager:close(dialog)
                    self:ask_description(app, title)
                end,
            },
        }},
    }
    show_input_dialog(dialog)
end

function Reporter:ask_description(app, title)
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = _("Bug description (optional)"),
        description = _("Steps to reproduce, expected vs. actual behavior"),
        input_type = "text",
        keyboard_visible = not ok_android,
        buttons = {{
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
            {
                text = _("Next"),
                is_enter_default = true,
                callback = function()
                    local description = (dialog:getInputText() or ""):match("^%s*(.-)%s*$")
                    UIManager:close(dialog)
                    self:ask_username(app, title, description)
                end,
            },
        }},
    }
    show_input_dialog(dialog)
end

function Reporter:ask_username(app, title, description)
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = _("GitHub username (optional)"),
        description = _("Enter your GitHub username to be tagged in the issue"),
        input_hint = _("username"),
        keyboard_visible = not ok_android,
        buttons = {{
            {
                text = _("Skip"),
                callback = function()
                    UIManager:close(dialog)
                    self:submit(app, title, description, "")
                end,
            },
            {
                text = _("Submit"),
                is_enter_default = true,
                callback = function()
                    local username = (dialog:getInputText() or ""):match("^%s*@?(.-)%s*$")
                    UIManager:close(dialog)
                    self:submit(app, title, description, username)
                end,
            },
        }},
    }
    show_input_dialog(dialog)
end

local function send_report(app, title, description, username)
    local ok_crash, crash_log = pcall(koreader_crash_log, app)
    if not ok_crash then crash_log = "" end
    local home = app.daemon:state_home()
    local zenpm_log = read_log_tail(home .. "/ZenPM.log")
    if not zenpm_log or zenpm_log == "" then
        zenpm_log = "ZenPM log unavailable"
    end
    local ok_companion, companion_log = pcall(android_companion_log, app)
    if ok_companion and companion_log ~= "" then
        zenpm_log = zenpm_log .. "\n\nAndroid companion log:\n" .. companion_log
    end
    zenpm_log = without_dhcpd_lines(zenpm_log)
    crash_log = without_dhcpd_lines(crash_log)

    local function upload_log(log)
        local called, uploaded, response = pcall(app.client.request, app.client, "POST", UPLOAD_URL, { log = log }, REPORT_TIMEOUT)
        if called and uploaded then return log_url(response) end
    end
    local uploaded_zenpm_log_url = upload_log(zenpm_log)
    local uploaded_crash_log_url = crash_log ~= "" and upload_log(crash_log) or nil
    local inline_log_limit = crash_log ~= "" and math.floor(MAX_INLINE_LOG / 2) or MAX_INLINE_LOG
    local inline_zenpm_log = truncate_utf8_bytes(zenpm_log, inline_log_limit, "\n...[truncated]")
    local inline_crash_log = truncate_utf8_bytes(crash_log, inline_log_limit, "\n...[truncated]")
    local body = issue_body(description, app, username, uploaded_zenpm_log_url, uploaded_crash_log_url, inline_zenpm_log, inline_crash_log)
    body = truncate_utf8_bytes(body, MAX_BODY, "\n...[truncated]")
    local report_title = truncate_utf8_bytes("[BUG] " .. title, MAX_TITLE + 6)
    local labels = { "bug" }
    if app.state.beta_updates then
        table.insert(labels, "beta")
    end
    return app.client:request("POST", PROXY_URL, {
        title = report_title,
        body = body,
        labels = labels,
    }, REPORT_TIMEOUT)
end

function Reporter:submit(app, title, description, username)
    Modals.status(_("Submitting report…"))
    UIManager:forceRePaint()
    UIManager:nextTick(function()
        UIManager:nextTick(function()
            local called, submitted, response, code = pcall(send_report, app, title, description, username)
            if called and submitted then
                Modals.notice(_("Bug report submitted!") .. "\n\n" .. (log_url(response) or ISSUES_URL))
            else
                local detail = called and (response or code) or submitted
                Modals.info(_("Failed to submit report: ") .. tostring(detail or _("unknown error")) .. "\n\n" .. ISSUES_URL)
            end
        end)
    end)
end

return Reporter
