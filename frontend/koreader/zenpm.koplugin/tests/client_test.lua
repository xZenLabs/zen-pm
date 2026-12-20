local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. package.path

local log_messages = {}
package.preload["json"] = function()
    return {
        encode = function() return '{"scan":true}' end,
        decode = function(value)
            if value == '{"ok":false,"failed":[{"name":"ReaderBackdrop","status":403}]}' then
                return { ok = false, failed = { { name = "ReaderBackdrop", status = 403 } } }
            end
            if value == '{"error":"ReaderBackdrop is limiting requests; try again in 2 minutes","retry_after":120}' then
                return { error = "ReaderBackdrop is limiting requests; try again in 2 minutes", retry_after = 120 }
            end
            if value == '{"error":"No network connection. Turn on Wi-Fi, then try again.","detail":"lookup"}' then
                return { error = "No network connection. Turn on Wi-Fi, then try again.", detail = "lookup" }
            end
            if value == '{"error":"The file is no longer on example.org (HTTP 404).","status":404}' then
                return { error = "The file is no longer on example.org (HTTP 404).", status = 404 }
            end
            if value == "<html>" then error("not JSON") end
            assert(value == '{"ok":true}')
            return { ok = true }
        end,
    }
end
package.preload["socket.http"] = function() return {} end
package.preload["ltn12"] = function() return {} end
package.preload["socket"] = function()
    return {
        gettime = function() return 1 end,
    }
end
package.preload["gettext"] = function() return function(value) return value end end
package.preload["logger"] = function()
    return {
        info = function(message) table.insert(log_messages, message) end,
    }
end
package.preload["zenpm_constants"] = function()
    return {
        API_BASE = "http://127.0.0.1:18765",
        PLUGIN_DIR = root,
        UNIX_SOCKET = "/tmp/zenpm.sock",
    }
end
local Client = require("client")
local unix_request
local client = Client:new({
    unix_http = {
        request = function(socket_path, method, path, body, timeout, accept)
            unix_request = {
                socket_path = socket_path,
                method = method,
                path = path,
                body = body,
                timeout = timeout,
                accept = accept,
            }
            return 200, { ["content-type"] = "application/json" }, '{"ok":true}'
        end,
    },
})

local ok, response = client:request("POST", "/koreader/plugins/scan", { scan = true })
assert(ok and response.ok)
assert(unix_request.socket_path == "/tmp/zenpm.sock")
assert(unix_request.method == "POST")
assert(unix_request.path == "/koreader/plugins/scan")
assert(unix_request.body == '{"scan":true}')
assert(unix_request.timeout == 4)
assert(unix_request.accept == "application/json, text/plain, */*")
assert(log_messages[1] == "ZenPM UDS POST /koreader/plugins/scan via /tmp/zenpm.sock started")
assert(log_messages[2] == "ZenPM UDS POST /koreader/plugins/scan via /tmp/zenpm.sock HTTP 200 after 0ms")

ok, response = client:download("/packages/example/icon")
assert(ok and response == '{"ok":true}')
assert(unix_request.method == "GET")
assert(unix_request.path == "/packages/example/icon")
assert(log_messages[3] == "ZenPM UDS GET /packages/example/icon via /tmp/zenpm.sock started")
assert(log_messages[4] == "ZenPM UDS GET /packages/example/icon via /tmp/zenpm.sock HTTP 200 after 0ms")

ok, response = client:download("/packages/readerbackdrop-test/preview")
assert(ok and response == '{"ok":true}')
assert(unix_request.path == "/packages/readerbackdrop-test/preview?async=1")
assert(unix_request.timeout == 4)

ok, response = client:check_zenpm_update("macos", true)
assert(ok and response.ok)
assert(unix_request.method == "POST" and unix_request.path == "/koreader/update/check?target=macos&beta=1")

ok, response = client:download_zenpm_update("ereader", "1.0", "v2+beta", true)
assert(ok and response.ok)
assert(unix_request.method == "POST")
assert(unix_request.path == "/koreader/update?target=ereader&current=1.0&release=v2%2Bbeta&beta=1")

ok, response = client:scan_installed_plugins()
assert(ok and response.ok)
assert(unix_request.method == "POST")
assert(unix_request.path == "/koreader/plugins/scan")
assert(unix_request.body == nil)
assert(unix_request.timeout == 60)

local original_request = client.request
local original_lfs = package.loaded["libs/libkoreader-lfs"]
package.loaded["libs/libkoreader-lfs"] = { currentdir = function() return "/koreader" end }
local extra_plugin_paths
_G.G_reader_settings = {
    readSetting = function(_i, key)
        assert(key == "extra_plugin_paths")
        return extra_plugin_paths
    end,
}
local scan_dirs
client.request = function(_i, method, path, body)
    assert(method == "POST" and path == "/koreader/plugins/scan")
    scan_dirs = body.plugin_dirs
    return true
end
extra_plugin_paths = "/mnt/us/extra plugins"
assert(client:scan_installed_plugins())
assert(#scan_dirs == 2 and scan_dirs[1] == "/koreader/plugins" and scan_dirs[2] == extra_plugin_paths)
extra_plugin_paths = { "plugins-user", "/mnt/us/extra plugins" }
assert(client:scan_installed_plugins())
assert(#scan_dirs == 3 and scan_dirs[2] == "/koreader/plugins-user" and scan_dirs[3] == extra_plugin_paths[2])
extra_plugin_paths = nil
assert(client:scan_installed_plugins())
assert(#scan_dirs == 1 and scan_dirs[1] == "/koreader/plugins")
_G.G_reader_settings = nil
package.loaded["libs/libkoreader-lfs"] = original_lfs
client.request = original_request

ok, response = client:get_log(5000)
assert(ok and response.ok)
assert(unix_request.method == "GET")
assert(unix_request.path == "/log?tail=5000")
assert(unix_request.timeout == 30)

local poll_timeout = { block = 1, total = 1 }
assert(client:get_log(200, poll_timeout))
assert(unix_request.timeout == 1)
assert(client:list_packages("kobo,koreader", false, false, false, poll_timeout))
assert(unix_request.timeout == 1)
assert(client:list_packages("kobo,koreader", false))
assert(unix_request.timeout == 20)

client.request = function(_i, method, path, body, timeout)
    assert(method == "GET")
    assert(path == "/packages/example%20package/release-notes?prerelease=1")
    assert(body == nil)
    assert(timeout.total == 35)
    return true, {}
end
assert(client:get_package_release_notes("example package", true))

client.request = function(_i, method, path, body)
    assert(method == "GET")
    assert(path == "/packages?platform=koreader&beta=1&alpha=1")
    assert(body == nil)
    return true, {}
end
assert(client:list_packages("koreader", false, true, true))

client.request = function(_i, method, path, body)
    assert(method == "POST")
    assert(path == "/packages/example%20package/update-ignored")
    assert(body.update_ignored == true)
    return true, {}
end
assert(client:set_package_updates_ignored("example package", true))

client.request = function(_i, method, path, body)
    assert(method == "POST")
    assert(path == "/packages/example%20package/update-ignored")
    assert(body.update_ignored == false)
    assert(body.update_ignored_version == "1.2.0")
    return true, {}
end
assert(client:set_package_updates_ignored("example package", false, "1.2.0"))

local requested_timeout

client.request = function(_i, method, path, body, timeout)
    assert(method == "GET")
    assert(path == "/packages/example%20package/readme")
    assert(body == nil)
    requested_timeout = timeout
    return true, {}
end

assert(client:get_package_readme("example package"))
assert(requested_timeout.block == 10)
assert(requested_timeout.total == 20)

client.request = function(_i, method, path, body, timeout)
    assert(method == "GET")
    assert(path == "/packages/example/releases")
    assert(body == nil)
    requested_timeout = timeout
    return true, {}
end

assert(client:get_package_releases("example"))
assert(requested_timeout.block == 10)
assert(requested_timeout.total == 35)

client.request = function(_i, method, path, body)
    assert(method == "GET")
    assert(path == "/packages/example/releases?github=1")
    assert(body == nil)
    return true, {}
end
assert(client:get_package_releases("example", true))

client.request = function(_i, method, path, body)
    assert(method == "POST")
    assert(path == "/packages/example/install?release=v2.0.0&github=1")
    assert(body == nil)
    return true, {}
end
assert(client:package_action("example", "install", nil, "v2.0.0", true))

client.request = function(_i, method, path, body, timeout)
    assert(method == "GET")
    assert(path == "/package-operations/op%201")
    assert(body == nil and timeout == poll_timeout)
    return true, { status = "running" }
end
assert(client:package_operation("op 1", poll_timeout))

client.request = function(_i, method, path, body)
    assert(method == "POST")
    assert(path == "/package-operations/op%201/cancel")
    assert(body == nil)
    return true, { status = "running", cancel_requested = true }
end
assert(client:cancel_package_operation("op 1"))

client.request = function(_i, method, path, body, timeout)
    assert(method == "POST")
    assert(path == "/repo/refresh?readerbackdrop=1")
    assert(body.page == 2 and body.search == "moon light")
    assert(body.tag == "minimalist")
    assert(body.sort_by == "createdAt" and body.collection == "library")
    assert(timeout.total == 60)
    return true, {}
end
assert(client:load_readerbackdrop(2, "moon light", "minimalist", "createdAt", "library"))

client.request = function(_i, method, path, body, timeout)
    assert(method == "POST" and path == "/repo/refresh?readerbackdrop=tags")
    assert(body.page == 2 and body.search == "cat" and body.sort_by == "name" and timeout.total == 60)
    return true, {}
end
assert(client:readerbackdrop_tags(2, "cat", "name"))

client.request = function(_i, method, path, body, timeout)
    assert(method == "POST" and path == "/repo/refresh?readerbackdrop=collections")
    assert(body.page == 3 and body.search == "manga" and body.sort_by == "follows" and timeout.total == 60)
    return true, {}
end
assert(client:readerbackdrop_collections(3, "manga", "follows"))

-- A rate limit reaches the user as the backend's sentence, with the wait.
client.request = function()
    return false, "ZenPM backend returned HTTP 429: {...}", 429, {},
        '{"error":"ReaderBackdrop is limiting requests; try again in 2 minutes","retry_after":120}'
end
for _i, call in ipairs({ "load_readerbackdrop", "readerbackdrop_tags", "readerbackdrop_collections" }) do
    local loaded, load_error, load_code = client[call](client, 1)
    assert(not loaded and load_code == 429, call)
    assert(load_error == "ReaderBackdrop is limiting requests; try again in 2 minutes", call)
end
client.request = function() return false, "ZenPM backend returned HTTP 502: <html>", 502, {}, "<html>" end
assert(select(2, client:load_readerbackdrop(1)) == "ZenPM backend returned HTTP 502: <html>")

-- A README or release notes that could not be fetched reach the user as the
-- backend's reason, with the website's HTTP status, not the backend's 502.
for _i, call in ipairs({ "get_package_readme", "get_package_release_notes" }) do
    client.request = function()
        return false, "ZenPM backend returned HTTP 502: {...}", 502, {},
            '{"error":"No network connection. Turn on Wi-Fi, then try again.","detail":"lookup"}'
    end
    local loaded, load_error, load_code = client[call](client, "reader")
    assert(not loaded and load_code == nil, call)
    assert(load_error == "No network connection. Turn on Wi-Fi, then try again.", call)
    client.request = function()
        return false, "ZenPM backend returned HTTP 502: {...}", 502, {},
            '{"error":"The file is no longer on example.org (HTTP 404).","status":404}'
    end
    loaded, load_error, load_code = client[call](client, "reader")
    assert(not loaded and load_code == 404 and load_error == "The file is no longer on example.org (HTTP 404).", call)
    client.request = function() return false, "ZenPM backend returned HTTP 502: <html>", 502, {}, "<html>" end
    loaded, load_error, load_code = client[call](client, "reader")
    assert(load_error == "ZenPM backend returned HTTP 502: <html>" and load_code == 502, call)
end

local refresh_requests = {}
client.request = function(_i, method, path, _j, timeout)
    refresh_requests[#refresh_requests + 1] = { method, path, timeout.total }
    return true, {}
end
assert(client:refresh_repos())
assert(client:refresh_repos(true))
assert(client:repo_refresh_status())
assert(refresh_requests[1][1] == "POST" and refresh_requests[1][2] == "/repo/refresh" and refresh_requests[1][3] == 60)
assert(refresh_requests[2][1] == "POST" and refresh_requests[2][2] == "/repo/refresh?async=1" and refresh_requests[2][3] == 1)
assert(refresh_requests[3][1] == "GET" and refresh_requests[3][2] == "/repo/refresh" and refresh_requests[3][3] == 1)

-- A failed refresh passes on the backend's list of unavailable repositories.
client.request = function()
    return false, "ZenPM backend returned HTTP 500", 500, {},
        '{"ok":false,"failed":[{"name":"ReaderBackdrop","status":403}]}'
end
local refreshed, refresh_error, refresh_code, refresh_failure = client:refresh_repos()
assert(not refreshed and refresh_error == "ZenPM backend returned HTTP 500" and refresh_code == 500)
assert(refresh_failure.failed[1].name == "ReaderBackdrop" and refresh_failure.failed[1].status == 403)
client.request = function() return false, "Could not connect to ZenPM backend" end
refreshed, refresh_error, refresh_code, refresh_failure = client:refresh_repos()
assert(not refreshed and refresh_error == "Could not connect to ZenPM backend" and refresh_failure == nil)

print("client tests passed")
