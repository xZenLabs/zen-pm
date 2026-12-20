local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. package.path

local releases = {
    {
        tag_name = "v1.0.1-beta1",
        prerelease = true,
        published_at = "2026-07-24T10:00:00Z",
        assets = {
            {
                name = "ZenPM-koreader-linux-1.0.1-beta1.zip",
                browser_download_url = "https://github.com/xZenLabs/zen-pm/releases/download/v1.0.1-beta1/ZenPM-koreader-linux-1.0.1-beta1.zip",
                digest = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            },
        },
    },
    {
        tag_name = "v1.0.0",
        prerelease = false,
        published_at = "2026-07-23T10:00:00Z",
        assets = {
            {
                name = "ZenPM-koreader-linux-1.0.0.zip",
                browser_download_url = "https://github.com/xZenLabs/zen-pm/releases/download/v1.0.0/ZenPM-koreader-linux-1.0.0.zip",
                digest = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            },
        },
    },
}

local requested_url
local requested_headers
local request_count = 0
local response_codes
local response_headers
local archive_requests = 0
local simulate_archive
local authorizations = {}
local resolver_refreshes = 0
local resolver_ready = false
local resolver_symbol = "res_init"
local token_home = "/tmp/zenpm-updater-token-test"
os.execute("mkdir -p " .. token_home)
local token_file = assert(io.open(token_home .. "/github_token.txt", "wb"))
token_file:write("developer-token\n")
token_file:close()

package.preload["ffi/archiver"] = function() return {} end
package.preload["json"] = function() return { decode = function() return releases end } end
package.preload["socket"] = function() return { gettime = function() return 0 end } end
package.preload["ffi"] = function()
    local function refresh(symbol)
        if symbol ~= resolver_symbol then error("symbol unavailable") end
        resolver_refreshes = resolver_refreshes + 1
        resolver_ready = true
    end
    return {
        cdef = function() end,
        C = {
            res_init = function() refresh("res_init") end,
            __res_init = function() refresh("__res_init") end,
        },
    }
end
-- Some KOReader builds expose socketutil without the timeout helpers.
package.preload["socketutil"] = function() return {} end
package.preload["gettext"] = function() return function(value) return value end end
package.preload["zenpm_constants"] = function() return { USER_AGENT = "ZenPM test agent" } end
package.preload["zenpm_util"] = function()
    return {
        path_exists = function() return false end,
        trim = function(value) return tostring(value or ""):match("^%s*(.-)%s*$") end,
    }
end
package.preload["ssl.https"] = function()
    return {
        request = function(options)
            assert(options.method == "GET" and options.redirect == false)
            request_count = request_count + 1
            requested_url = options.url
            requested_headers = options.headers
            authorizations[#authorizations + 1] = options.headers.Authorization or ""
            if resolver_symbol and not resolver_ready then
                return nil, "temporary failure in name resolution"
            end
            resolver_ready = false
            if request_count == 1 then return nil, "wantread" end
            if response_codes and response_codes[1] == "network failure" then
                return nil, "network failure"
            end
            if options.url == simulate_archive then
                archive_requests = archive_requests + 1
                if archive_requests == 1 then
                    options.sink("partial archive")
                    return nil, "wantread"
                end
                options.sink("complete archive")
                return nil, "timeout"
            end
            options.sink("[]")
            return 1, response_codes and table.remove(response_codes, 1) or 200, response_headers or {}, "OK"
        end,
    }
end
package.preload["ltn12"] = function()
    return { sink = {
        table = function(target) return function(chunk) table.insert(target, chunk) end end,
        file = function(file) return function(chunk) assert(file:write(chunk)) return 1 end end,
    } }
end

local Updater = require("updater")
local daemon = {
    detect_platform = function() return "desktop" end,
    host_backend_platform = function() return "linux" end,
    is_android = function() return false end,
    plugin_version = function() return "1.0.0" end,
    state_home = function() return token_home end,
}

local ok, version = Updater:check(daemon, true, true)
assert(ok and version == "1.0.1-beta1")
assert(request_count == 2)
assert(resolver_refreshes == 2)
assert(requested_url:match("&cache_bust=%d+$"))
assert(requested_headers.Authorization == "Bearer developer-token")
-- GitHub sees the same User-Agent as every other ZenPM request.
assert(requested_headers["User-Agent"] == "ZenPM test agent")

ok, version = Updater:check(daemon, false)
assert(ok and version == "up_to_date")
assert(not requested_url:find("cache_bust", 1, true))

resolver_symbol = "__res_init"
ok, version = Updater:check(daemon, true)
assert(ok and version == "1.0.1-beta1")
assert(resolver_refreshes == 4)

-- Platforms without either resolver symbol still use their normal HTTPS stack.
resolver_symbol = nil
ok, version = Updater:check(daemon, true)
assert(ok and version == "1.0.1-beta1")

local android_daemon = {
    is_android = function() return true end,
    plugin_version = function() return "1.7.5" end,
    android_companion_version = function() return "1.7.4" end,
}
ok, version = Updater:check_version(android_daemon, "1.7.5")
assert(ok and version == "1.7.5")

local ereader_daemon = {
    detect_platform = function() return "ereader" end,
    host_backend_platform = function() return "linux" end,
    is_android = function() return false end,
    plugin_version = function() return "1.0.0" end,
}

ok, version = Updater:check(ereader_daemon, true)
assert(not ok)
assert(version:find("expected ZenPM%-koreader%-ereader%-1%.0%.1%-beta1%.zip"))

local standalone_ok, standalone_err = Updater:install_kindle_standalone({
    kindle_homepage_install_supported = function() return false end,
}, false, true)
assert(not standalone_ok)
assert(standalone_err == "Kindle standalone is not supported on this device.")

for _i, case in ipairs({
    { codes = { 401, 200 }, attempts = 2 },
    { codes = { 401, 401 }, attempts = 2, err = "Authenticated GitHub request returned HTTP 401; anonymous retry failed: GitHub returned HTTP 401" },
    { codes = { 401, 403 }, attempts = 2, err = "Authenticated GitHub request returned HTTP 401; anonymous retry failed: GitHub returned HTTP 403" },
    { codes = { 401, "network failure" }, attempts = 3,
      err = "Authenticated GitHub request returned HTTP 401; anonymous retry failed: Could not connect to GitHub: network failure (api.github.com)" },
    { codes = { 403 }, attempts = 1, err = "GitHub returned HTTP 403" },
}) do
    response_codes = case.codes
    local before = request_count
    ok, version = Updater:check(daemon, true)
    assert(request_count == before + case.attempts)
    assert(authorizations[before + 1] == "Bearer developer-token")
    if case.attempts >= 2 then assert(authorizations[before + 2] == "") end
    if case.err then
        assert(not ok and version == case.err)
    else
        assert(ok and version == "1.0.1-beta1")
    end
end
token_file = assert(io.open(token_home .. "/github_token.txt", "rb"))
assert(token_file:read("*a") == "developer-token\n")
token_file:close()

os.remove(token_home .. "/github_token.txt")
response_codes = { 401 }
local before = request_count
ok, version = Updater:check(daemon, true)
assert(not ok and version == "GitHub returned HTTP 401")
assert(request_count == before + 1)
assert(authorizations[request_count] == "")

-- Download failures and untrusted redirects must stop before installation.
package.preload["libs/libkoreader-lfs"] = function()
    return { attributes = function(path) return path == token_home and { mode = "directory" } or nil end }
end
require("zenpm_constants").PLUGIN_DIR = token_home .. "/zenpm.koplugin"
require("zenpm_util").sh_quote = function(value) return "'" .. tostring(value) .. "'" end
local execute = os.execute
os.execute = function() return 0 end
for _i, case in ipairs({
    { codes = { 200, 504 }, err = "GitHub download returned HTTP 504" },
    { codes = { 200, 302 }, err = "GitHub supplied an invalid download redirect." },
    { codes = { 200, 302 }, location = "https://example.com/ZenPM.zip",
      err = "GitHub supplied an untrusted download URL." },
    { codes = { 200, 302 }, location = "//example.com/ZenPM.zip",
      err = "GitHub supplied an untrusted download URL." },
}) do
    response_codes = case.codes
    response_headers = { location = case.location }
    before = request_count
    local called, update_ok, update_err = pcall(Updater.update, Updater, daemon, true, true)
    assert(called, update_ok)
    assert(not update_ok and update_err == case.err)
    assert(request_count == before + 2)
    assert(requested_url == releases[1].assets[1].browser_download_url)
end
response_codes = { 200, 302 }
simulate_archive = "https://release-assets.githubusercontent.com/example/archive.zip"
response_headers = { location = simulate_archive }
local progress = {}
releases[1].assets[1].size = 64
local update_ok, update_err = Updater:update(daemon, true, true, function(stage, done, total)
    assert(stage == "downloading" and total == 64)
    table.insert(progress, done)
end)
assert(progress[#progress - 1] == #"partial archive" and progress[#progress] == #"complete archive")
assert(not update_ok and update_err == "Connection to release-assets.githubusercontent.com timed out (timeout).")
assert(archive_requests == 2)
assert(io.open(token_home .. "/.zenpm-update.zip", "rb") == nil)
response_headers = nil
-- A completed backend download is verified before extraction. It must
-- never trigger another request or touch paths outside the staging area.
local archive_name = "zenpm-update-123.zip"
local archive_path = token_home .. "/tmp/" .. archive_name
local digest = releases[1].assets[1].digest
local update = { version = "1.0.1-beta1", archive = archive_name, digest = digest }
local actual = string.rep("0", 64)
package.preload["ffi/sha2"] = function()
    return { sha256 = function() return function(data)
        if not data then return actual end
        assert(data == "test archive")
    end end }
end
execute("mkdir -p " .. token_home .. "/tmp")
local function stage()
    local file = assert(io.open(archive_path, "wb"))
    file:write("test archive")
    file:close()
end
before = request_count
stage()
assert(not Updater:install_download(daemon, { archive = "../" .. archive_name, digest = digest }))
update_ok, update_err = Updater:install_download(daemon, update)
assert(not update_ok and update_err == "Downloaded update checksum did not match.")
assert(not io.open(archive_path, "rb"))
actual = digest:sub(8)
stage()
require("zenpm_util").ensure_dir = function() return true end
require("ffi/archiver").Reader = { new = function()
    return { open = function(_i, path)
        assert(path == archive_path)
        return false
    end }
end }
update_ok, update_err = Updater:install_download(daemon, update)
assert(not update_ok and update_err == "Could not open update archive.")
assert(not io.open(archive_path, "rb") and before == request_count)
os.execute = execute
os.execute("rmdir " .. token_home .. "/tmp " .. token_home)

print("updater tests passed")
