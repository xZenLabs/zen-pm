local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. package.path

-- LuaFileSystem, or the copy built with the KOReader emulator ($KOREADER_DIR, else ../koreader).
local ok_lfs, lfs = pcall(require, "lfs")
if not ok_lfs then
    local koreader = os.getenv("KOREADER_DIR") or root .. "/../../../../koreader"
    local found = assert(io.popen('ls -d "' .. koreader .. '"/base/build/*/libs/libkoreader-lfs.so 2>/dev/null'))
    local library = found:read("*l")
    found:close()
    lfs = assert(library and package.loadlib(library, "luaopen_lfs"),
        "images_test needs LuaFileSystem: install lfs or build the KOReader emulator")()
end
local cache_root = os.tmpname()
os.remove(cache_root)
assert(lfs.mkdir(cache_root))

package.preload["zenpm_constants"] = function()
    return {
        ASSET_DIR = root .. "/assets",
        CATEGORIES = {},
    }
end
package.preload["datastorage"] = function()
    return {
        getSettingsDir = function()
            return cache_root
        end,
        getFullDataDir = function() return cache_root end,
    }
end
package.preload["libs/libkoreader-lfs"] = function()
    return lfs
end

local hashes = {}
local hash_count = 0
package.preload["ffi/sha2"] = function()
    return {
        sha256 = function(value)
            if not hashes[value] then
                hash_count = hash_count + 1
                hashes[value] = string.format("%064x", hash_count)
            end
            return hashes[value]
        end,
    }
end

local function load_images()
    package.loaded["ui/images"] = nil
    return require("ui/images")
end

local function path_exists(path)
    return lfs.attributes(path, "mode") == "file"
end

local function remove_tree(path)
    for name in lfs.dir(path) do
        if name ~= "." and name ~= ".." then
            local child = path .. "/" .. name
            if lfs.attributes(child, "mode") == "directory" then
                remove_tree(child)
            else
                assert(os.remove(child))
            end
        end
    end
    assert(lfs.rmdir(path))
end

local downloads = 0
local payload = "first image"
local client = {
    download = function()
        downloads = downloads + 1
        return true, payload, 200, { ["content-type"] = "image/png" }
    end,
}
local url = "https://example.invalid/icon.png"

local Images = load_images()
local first = assert(Images.file_for(client, "android", url))
assert(downloads == 1)
assert(path_exists(first))

Images = load_images()
assert(Images.file_for(client, "android", url) == first)
assert(downloads == 1)

local preview_path = "/packages/readerbackdrop-test/preview"
local requested_preview
local preview_file = assert(Images.file_for({
    download = function(_i, value)
        requested_preview = value
        return true, "preview image", 200, {
            ["content-type"] = "image/png",
            ["X-ZenPM-Transparent"] = "true",
        }
    end,
}, "android", preview_path))
assert(requested_preview == preview_path and preview_file ~= preview_path and path_exists(preview_file))
assert(Images.is_transparent(preview_path))
Images = load_images()
assert(Images.cached_file("android", preview_path) == preview_file)
assert(Images.is_transparent(preview_path))

local pending_path = "/packages/readerbackdrop-pending/preview"
assert(Images.file_for({
    download = function() return true, nil, 202 end,
}, "android", pending_path) == nil)
assert(not Images.is_failed(pending_path))
assert(Images.is_transparent(pending_path) == nil)

Images.invalidate_cache()
assert(Images.cached_file("android", url) == nil)
payload = "updated image"
local updated = assert(Images.file_for(client, "android", url))
assert(downloads == 2)
assert(updated ~= first)
assert(path_exists(updated))
assert(not path_exists(first))

Images.invalidate_cache()
local unchanged = assert(Images.file_for(client, "android", url))
assert(downloads == 3)
assert(unchanged == updated)

Images = load_images()
assert(Images.cached_file("android", url) == updated)
assert(os.remove(updated))
Images = load_images()
assert(Images.cached_file("android", url) == nil)
assert(Images.file_for(client, "android", url) == updated)
assert(downloads == 4)

Images.invalidate_cache(false)
assert(Images.file_for(client, "android", url) == updated)
assert(downloads == 4)
local ref_path = cache_root .. "/ZenPM/cache/koreader-images/url-" .. hashes[url] .. ".ref"
local yesterday = os.time() - 86401
assert(lfs.touch(ref_path, yesterday, yesterday))
Images.invalidate_cache(false)
assert(Images.cached_file("android", url) == nil)
assert(Images.file_for(client, "android", url) == updated)
assert(downloads == 5)
Images.invalidate_cache(false)
assert(Images.file_for(client, "android", url) == updated)
assert(downloads == 5, "unchanged images must renew their freshness timestamp")
assert(lfs.touch(ref_path, yesterday, yesterday))
Images.invalidate_cache(false)
assert(Images.file_for({ download = function() return false end }, "android", url) == updated)
assert(lfs.attributes(ref_path, "modification") == yesterday, "failed downloads must not renew freshness")

for i = 1, 256 do
    payload = "image " .. i
    local extra_url = "https://example.invalid/image-" .. i .. ".png"
    assert(Images.file_for(client, "android", extra_url))
end

local image_count = 0
local cache_dir = cache_root .. "/ZenPM/cache/koreader-images"
for name in lfs.dir(cache_dir) do
    if name:match("^image%-") then
        image_count = image_count + 1
    end
end
assert(image_count <= 256)

assert(Images.file_for(client, "android", root .. "/assets/packages.svg")
    == root .. "/assets/packages.svg")

assert(Images.asset("close.svg") == root .. "/assets/close.svg")
local active_dir = cache_root .. "/icons/zen/solar"
local custom = { close = active_dir .. "/close.png", ["star.full"] = active_dir .. "/star.full.svg" }
package.loaded["common/icon_packs"] = {
    getActivePackDirectory = function() return active_dir end,
    resolve = function(name, dir)
        return custom[name] or (dir and dir .. name .. ".svg") or "/resources/icons/" .. name .. ".svg"
    end,
}
assert(Images.asset("close.svg") == custom.close)
assert(Images.asset("star.filled.svg") == custom["star.full"])
assert(Images.asset("verified.svg") == root .. "/assets/verified.svg")
assert(Images.custom_icon("sort") == nil, "stock icons must not replace missing custom glyphs")
assert(Images.package_icon({ icon_url = url }) == url)
active_dir = cache_root .. "/icons/zen/other"
custom = { close = active_dir .. "/close.svg" }
assert(Images.asset("close.svg") == custom.close, "follow the selected pack")
active_dir = nil
custom = { close = cache_root .. "/icons/close.svg" }
assert(Images.asset("close.svg") == custom.close, "support loose custom icons")
require("zenpm_constants").CATEGORIES = { { id = "fonts", icon = "fonts.svg" } }
custom.fonts = cache_root .. "/icons/fonts.png"
local font_icon, is_icon = Images.package_icon({ category = "fonts" })
assert(font_icon == custom.fonts and is_icon, "custom PNG category icons must retain icon rendering")
custom = {}
assert(Images.asset("close.svg") == root .. "/assets/close.svg", "disabled custom icons keep bundled assets")
local legacy_packs = package.loaded["common/icon_packs"]
package.loaded["common/ui/icons/icon_packs"] = {
    getActivePackDirectory = function() return cache_root .. "/icons" end,
    resolve = function(name) return name == "close" and cache_root .. "/icons/v5-close.svg" or nil end,
}
assert(Images.custom_icon("close") == cache_root .. "/icons/v5-close.svg", "ZenOS 5.0's module name wins")
package.loaded["common/ui/icons/icon_packs"] = nil
assert(package.loaded["common/icon_packs"] == legacy_packs)
package.loaded["common/icon_packs"] = nil

remove_tree(cache_root)
print("images tests passed")
