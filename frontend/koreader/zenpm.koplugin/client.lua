local JSON = require("json")
local http = require("socket.http")
local ltn12 = require("ltn12")
local socket = require("socket")
local _ = require("gettext")

local Constants = require("zenpm_constants")

local ok_https, https = pcall(require, "ssl.https")
local ok_socketutil, socketutil = pcall(require, "socketutil")
local ok_logger, logger = pcall(require, "logger")
-- Only KOReader's Android device loads it: a require elsewhere is a slow failed search.
local ok_android = package.loaded["android"] ~= nil

local Client = {}
local UI_BLOCK_TIMEOUT_SECONDS = ok_android and 10 or 1
local UI_TOTAL_TIMEOUT_SECONDS = ok_android and 30 or 4
local REPO_REFRESH_TIMEOUT = { block = 10, total = 60 }
local PACKAGE_LIST_TIMEOUT = { block = 5, total = 20 }
local PACKAGE_README_TIMEOUT = { block = 10, total = 20 }
local PACKAGE_RELEASES_TIMEOUT = { block = 10, total = 35 }
local PLUGIN_SCAN_TIMEOUT = { block = 10, total = 60 }
local LOG_TIMEOUT = { block = 5, total = 30 }

local function url_encode(value)
    value = tostring(value or "")
    return (value:gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function request_target(url)
    if url:sub(1, #Constants.API_BASE) == Constants.API_BASE then
        return _("ZenPM backend")
    end
    local host = (url:match("^https?://([^/%?#:]+)") or ""):lower()
    if host == "github.com" or host:match("%.github%.com$") or host:match("githubusercontent%.com$") then
        return _("GitHub")
    end
    if host:match("^zen%-pm%-reporter%.") then
        return _("ZenPM bug reporter")
    end
    return _("remote server")
end

local function connection_error(url, detail)
    return _("Could not connect to ") .. request_target(url) .. ": "
        .. tostring(detail or _("request failed"))
end

local function http_error(url, code, detail)
    local message = request_target(url) .. _(" returned HTTP ") .. tostring(code)
    if detail and detail ~= "" then
        message = message .. ": " .. detail
    end
    return message
end

local function request_log_prefix(method, path, url, unix_socket, backend_path)
    if unix_socket and backend_path then
        return "ZenPM UDS " .. method .. " " .. path .. " via " .. unix_socket
    end
    return "ZenPM HTTP " .. method .. " " .. url
end

local function log_request(prefix, started_at, outcome)
    if not (ok_logger and logger and logger.info) then return end
    local elapsed_ms = math.floor((socket.gettime() - started_at) * 1000)
    logger.info(prefix .. " " .. outcome .. " after " .. elapsed_ms .. "ms")
end

function Client:new(opts)
    opts = opts or {}
    local unix_socket = opts.unix_socket_path
    if unix_socket == nil and not ok_android then
        unix_socket = Constants.UNIX_SOCKET
    end
    local o = {
        base_url = opts.base_url or Constants.API_BASE,
        unix_socket = unix_socket,
        unix_http = opts.unix_http,
    }
    if o.unix_socket and not o.unix_http then
        local ok, transport = pcall(dofile, Constants.PLUGIN_DIR .. "/unix_http.lua")
        if ok then
            o.unix_http = transport
        else
            o.unix_http_error = transport
        end
    end
    setmetatable(o, self)
    self.__index = self
    return o
end

function Client:build_url(path)
    if tostring(path or ""):match("^https?://") then
        return path
    end
    return self.base_url .. path
end

function Client:request(method, path, body, timeout)
    local backend_path = not tostring(path or ""):match("^https?://")
    local url = self:build_url(path)
    local started_at = socket.gettime()
    local log_prefix = request_log_prefix(method, path, url, self.unix_socket, backend_path)
    if ok_logger and logger and logger.info then
        logger.info(log_prefix .. " started")
    end
    local sink = {}
    local headers = {
        ["Accept"] = "application/json, text/plain, */*",
    }
    local body_json

    if body ~= nil then
        body_json = JSON.encode(body)
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#body_json)
    end

    local code, resp_headers, status
    local text
    if self.unix_socket and backend_path then
        if not self.unix_http then
            local err = connection_error(url, self.unix_http_error or _("Unix socket support is unavailable."))
            log_request(log_prefix, started_at, err)
            return false, err
        end
        local response_body
        code, resp_headers, response_body, status = self.unix_http.request(
            self.unix_socket,
            method,
            path,
            body_json,
            timeout and timeout.total or UI_TOTAL_TIMEOUT_SECONDS,
            headers["Accept"])
        text = response_body or ""
    else
        local request = {
            url = url,
            method = method,
            headers = headers,
            sink = ltn12.sink.table(sink),
            source = body_json and ltn12.source.string(body_json) or nil,
        }

        local requester = http
        if url:match("^https://") then
            if not ok_https then
                local err = connection_error(url, _("HTTPS support is unavailable in this KOReader build."))
                log_request(log_prefix, started_at, err)
                return false, err
            end
            requester = https
        end

        if ok_socketutil then
            socketutil:set_timeout(
                timeout and timeout.block or UI_BLOCK_TIMEOUT_SECONDS,
                timeout and timeout.total or UI_TOTAL_TIMEOUT_SECONDS)
        end

        local called, result, request_code
        called, result, request_code, resp_headers, status = pcall(requester.request, request)

        if ok_socketutil then
            socketutil:reset_timeout()
        end
        if not called then request_code = result end
        code = request_code
        text = table.concat(sink)
    end

    local numeric_code = tonumber(code)
    if not numeric_code then
        local err = connection_error(url, code or status or _("network error"))
        log_request(log_prefix, started_at, err)
        return false, err
    end
    if numeric_code < 200 or numeric_code >= 300 then
        local detail = text ~= "" and text or nil
        local err = http_error(url, numeric_code, detail)
        log_request(log_prefix, started_at, err)
        return false, err, numeric_code, resp_headers, text
    end
    if text == "" then
        log_request(log_prefix, started_at, "HTTP " .. numeric_code)
        return true, nil, numeric_code, resp_headers
    end

    local ok, decoded = pcall(JSON.decode, text)
    if ok then
        log_request(log_prefix, started_at, "HTTP " .. numeric_code)
        return true, decoded, numeric_code, resp_headers
    end
    log_request(log_prefix, started_at, "HTTP " .. numeric_code)
    return true, text, numeric_code, resp_headers
end

function Client:download(path)
    local backend_path = not tostring(path or ""):match("^https?://")
    local prepared_preview = tostring(path or ""):match("^/packages/[^/]+/preview$") ~= nil
    local request_path = prepared_preview and (path .. "?async=1") or path
    local url = self:build_url(request_path)
    local started_at = socket.gettime()
    local log_prefix = request_log_prefix("GET", request_path, url, self.unix_socket, backend_path)
    if ok_logger and logger and logger.info then
        logger.info(log_prefix .. " started")
    end
    local sink = {}
    local accept = "image/svg+xml,image/png,image/jpeg,image/gif,*/*"
    local code, resp_headers, status
    local response_body
    if self.unix_socket and backend_path then
        if not self.unix_http then
            local err = connection_error(url, self.unix_http_error or _("Unix socket support is unavailable."))
            log_request(log_prefix, started_at, err)
            return false, err
        end
        code, resp_headers, response_body, status = self.unix_http.request(
            self.unix_socket,
            "GET",
            request_path,
            nil,
            UI_TOTAL_TIMEOUT_SECONDS,
            accept)
    else
        local request = {
            url = url,
            method = "GET",
            headers = {
                ["Accept"] = accept,
            },
            sink = ltn12.sink.table(sink),
        }

        local requester = http
        if url:match("^https://") then
            if not ok_https then
                local err = connection_error(url, _("HTTPS support is unavailable in this KOReader build."))
                log_request(log_prefix, started_at, err)
                return false, err
            end
            requester = https
        end

        if ok_socketutil then
            socketutil:set_timeout(UI_BLOCK_TIMEOUT_SECONDS, UI_TOTAL_TIMEOUT_SECONDS)
        end

        code, resp_headers, status = socket.skip(1, requester.request(request))

        if ok_socketutil then
            socketutil:reset_timeout()
        end
        response_body = table.concat(sink)
    end

    local numeric_code = tonumber(code)
    if not numeric_code then
        local err = connection_error(url, code or status or _("download failed"))
        log_request(log_prefix, started_at, err)
        return false, err
    end
    if numeric_code < 200 or numeric_code >= 300 then
        local err = http_error(url, numeric_code, nil)
        log_request(log_prefix, started_at, err)
        return false, err, numeric_code, resp_headers
    end
    log_request(log_prefix, started_at, "HTTP " .. numeric_code)
    return true, response_body or "", numeric_code, resp_headers
end

function Client:health()
    -- Startup runs on KOReader's UI thread. A daemon that is unavailable or
    -- wedged must not make the reader appear unresponsive while it is probed.
    return self:request("GET", "/health", nil, { block = 1, total = 1 })
end

function Client:list_repos()
    return self:request("GET", "/repos", nil)
end

function Client:add_repo(name, url)
    return self:request("POST", "/repos", { name = name, url = url })
end

function Client:remove_repo(name)
    return self:request("DELETE", "/repos/" .. url_encode(name), nil)
end

function Client:refresh_repos(async)
    if async then
        return self:request("POST", "/repo/refresh?async=1", nil, { block = 1, total = 1 })
    end
    local ok, data, code, _headers, body = self:request("POST", "/repo/refresh", nil, REPO_REFRESH_TIMEOUT)
    if ok then return ok, data, code end
    -- A failed refresh still names the repositories that could not be fetched.
    local decoded, details = pcall(JSON.decode, body or "")
    return ok, data, code, decoded and type(details) == "table" and details or nil
end

function Client:repo_refresh_status()
    return self:request("GET", "/repo/refresh", nil, { block = 1, total = 1 })
end

-- The backend explains a failure in its JSON body, such as how long a rate
-- limit lasts. Show that sentence, not the HTTP status wrapped around it.
local function backend_error(ok, data, code, headers, body)
    if not ok then
        local decoded, details = pcall(JSON.decode, body or "")
        if decoded and type(details) == "table" and type(details.error) == "string" and details.error ~= "" then
            data = details.error
        end
    end
    return ok, data, code, headers
end

function Client:load_readerbackdrop(page, search, tag, sort_by, collection)
    return backend_error(self:request("POST", "/repo/refresh?readerbackdrop=1", {
        page = page,
        search = search or "",
        tag = tag or "",
        sort_by = sort_by or "downloads",
        collection = collection or "",
    }, REPO_REFRESH_TIMEOUT))
end

-- sort_by is "popular" (the most used first) or "name".
function Client:readerbackdrop_tags(page, search, sort_by)
    return backend_error(self:request("POST", "/repo/refresh?readerbackdrop=tags", {
        page = page or 1,
        search = search or "",
        sort_by = sort_by or "popular",
    }, REPO_REFRESH_TIMEOUT))
end

-- sort_by is "likes", "follows" or "newest".
function Client:readerbackdrop_collections(page, search, sort_by)
    return backend_error(self:request("POST", "/repo/refresh?readerbackdrop=collections", {
        page = page or 1,
        search = search or "",
        sort_by = sort_by or "likes",
    }, REPO_REFRESH_TIMEOUT))
end

function Client:scan_installed_plugins()
    local body
    local settings = rawget(_G, "G_reader_settings")
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    local cwd = ok and lfs.currentdir()
    if settings and cwd then
        -- Resolve relative paths in KOReader's working directory, which may
        -- differ from the backend's (especially with the Android companion).
        local dirs = { cwd .. "/plugins" }
        local extra = settings:readSetting("extra_plugin_paths")
        if type(extra) == "string" then extra = { extra } end
        if type(extra) == "table" then
            for _i, path in ipairs(extra) do
                if type(path) == "string" and path ~= "" then
                    table.insert(dirs, path:sub(1, 1) == "/" and path or cwd .. "/" .. path)
                end
            end
        end
        body = { plugin_dirs = dirs }
    end
    return self:request("POST", "/koreader/plugins/scan", body, PLUGIN_SCAN_TIMEOUT)
end

function Client:list_packages(platform, check_updates, allow_prerelease, allow_alpha, timeout)
    local path = "/packages"
    local query = {}
    if platform and platform ~= "" then
        table.insert(query, "platform=" .. url_encode(platform))
    end
    if check_updates then
        table.insert(query, "check_updates=1")
    end
    if allow_prerelease then
        table.insert(query, "beta=1")
    end
    if allow_alpha then
        table.insert(query, "alpha=1")
    end
    if #query > 0 then
        path = path .. "?" .. table.concat(query, "&")
    end
    return self:request("GET", path, nil, timeout or PACKAGE_LIST_TIMEOUT)
end

function Client:package_action(id, action, asset, release, direct_github)
    local path = "/packages/" .. url_encode(id) .. "/" .. action
    local query = {}
    if asset and asset ~= "" then
        table.insert(query, "asset=" .. url_encode(asset))
    end
    if release and release ~= "" then
        table.insert(query, "release=" .. url_encode(release))
    end
    if direct_github then
        table.insert(query, "github=1")
    end
    if #query > 0 then
        path = path .. "?" .. table.concat(query, "&")
    end
    return self:request("POST", path, nil)
end

function Client:check_zenpm_update(target, beta)
    local path = "/koreader/update/check?target=" .. url_encode(target)
    if beta then path = path .. "&beta=1" end
    return self:request("POST", path, nil)
end

function Client:download_zenpm_update(target, current, release, beta)
    local path = "/koreader/update?target=" .. url_encode(target) .. "&current=" .. url_encode(current)
    if release then path = path .. "&release=" .. url_encode(release) end
    if beta then path = path .. "&beta=1" end
    return self:request("POST", path, nil)
end

function Client:package_operation(id, timeout)
    return self:request("GET", "/package-operations/" .. url_encode(id), nil, timeout)
end

-- Asks the backend to stop an operation. It stops at once while downloading;
-- a step that is changing files finishes first (the reply reports applying).
function Client:cancel_package_operation(id)
    return self:request("POST", "/package-operations/" .. url_encode(id) .. "/cancel", nil)
end

function Client:set_package_updates_ignored(id, ignored, ignored_version)
    local body = {
        update_ignored = ignored == true,
    }
    if ignored_version ~= nil then
        body.update_ignored_version = tostring(ignored_version)
    end
    return self:request("POST", "/packages/" .. url_encode(id) .. "/update-ignored", body)
end

function Client:update_all_packages()
    return self:request("POST", "/packages/update", nil)
end

function Client:get_package_assets(id)
    return self:request("GET", "/packages/" .. url_encode(id) .. "/assets", nil)
end

-- A README or release notes come from another website. When it cannot be
-- fetched, the backend says why in a sentence, and gives the HTTP status the
-- website answered, if any: return those, not its own HTTP 502.
local function content_error(ok, data, code, headers, body)
    if not ok then
        local decoded, details = pcall(JSON.decode, body or "")
        if decoded and type(details) == "table" and type(details.error) == "string" and details.error ~= "" then
            data = details.error
            code = tonumber(details.status)
        end
    end
    return ok, data, code, headers
end

function Client:get_package_readme(id)
    return content_error(self:request("GET", "/packages/" .. url_encode(id) .. "/readme", nil, PACKAGE_README_TIMEOUT))
end

function Client:get_package_release_notes(id, prerelease)
    local path = "/packages/" .. url_encode(id) .. "/release-notes"
    if prerelease then
        path = path .. "?prerelease=1"
    end
    return content_error(self:request("GET", path, nil, PACKAGE_RELEASES_TIMEOUT))
end

function Client:get_package_releases(id, direct_github)
    local path = "/packages/" .. url_encode(id) .. "/releases"
    if direct_github then path = path .. "?github=1" end
    return self:request("GET", path, nil, PACKAGE_RELEASES_TIMEOUT)
end

function Client:get_log(tail, timeout)
    return self:request("GET", "/log?tail=" .. tostring(tail or 500), nil, timeout or LOG_TIMEOUT)
end

function Client:start_update()
    return self:request("POST", "/update", nil)
end

function Client:post_log(message)
    return self:request("POST", "/log/client", { message = message })
end

return Client
