local Constants = require("zenpm_constants")
local I18n = dofile(Constants.PLUGIN_DIR .. "/i18n.lua")
local Util = require("zenpm_util")
local _ = require("gettext")

local Models = {}

function Models.repo_display_name(name)
    if name == Constants.REPO_ZENLABS_NAME then
        return I18n.dynamic_or(Constants.REPO_ZENLABS_DISPLAY, Constants.REPO_ZENLABS_DISPLAY)
    end
    return name
end

function Models.package_verified(pkg)
    local trust = pkg and pkg.repo_trust or ""
    return pkg and (pkg.repo_default
        or trust == "trusted"
        or trust == "signed"
        or pkg.repo == Constants.REPO_ZENLABS_NAME
        or pkg.repo == Constants.REPO_KINDLEFORGE_NAME) or false
end

function Models.repo_verified(repo)
    local trust = repo and repo.trust or ""
    return repo and (repo.default or trust == "trusted" or trust == "signed") or false
end

function Models.find_package(packages, id)
    return Util.table_find(packages, function(pkg)
        return pkg.id == id or pkg.name == id
    end)
end

function Models.filter_packages(packages, query)
    query = Util.trim(query):lower()
    if query == "" then
        return packages or {}
    end
    local out = {}
    for _i, pkg in ipairs(packages or {}) do
        local title = table.concat({
            tostring(pkg.name or ""),
            tostring(I18n.dynamic(pkg.name) or ""),
        }, " "):lower()
        if title:find(query, 1, true) then
            table.insert(out, pkg)
        end
    end
    return out
end

function Models.filter_packages_by_tag(packages, wanted)
    wanted = Util.trim(wanted):lower()
    if wanted == "" then return packages or {} end
    local out = {}
    for _i, pkg in ipairs(packages or {}) do
        for _j, tag in ipairs(type(pkg.tags) == "table" and pkg.tags or {}) do
            if Util.trim(tag):lower() == wanted then
                table.insert(out, pkg)
                break
            end
        end
    end
    return out
end

local function normalize_category(value)
    value = Util.trim(tostring(value or "")):lower()
    value = value:gsub("[%s_%-]+", "")
    if value == "game" then
        return "games"
    end
    if value == "utilities" then
        return "utility"
    end
    if value == "patch" or value == "patches"
            or value == "koreaderpatch" or value == "koreaderpatches" then
        return "koreaderpatches"
    end
    if value == "iconpack" or value == "zeniconpack" or value == "zeniconpacks" then
        return "iconpacks"
    end
    return value
end

function Models.category_label(category)
    return I18n.dynamic_or(category and category.label, tostring(category and category.id or ""))
end

local function is_kindle_scriptlets_category(category)
    return normalize_category(category and category.id) == normalize_category(Constants.KINDLE_SCRIPTLETS_CATEGORY.id)
end

function Models.category_for_id(id, show_kindle_scriptlets)
    id = normalize_category(id)
    for _i, category in ipairs(Constants.CATEGORIES) do
        if normalize_category(category.id) == id or normalize_category(category.label) == id then
            return category
        end
    end
    local category = Constants.KINDLE_SCRIPTLETS_CATEGORY
    if show_kindle_scriptlets
            and (normalize_category(category.id) == id or normalize_category(category.label) == id) then
        return category
    end
    return nil
end

function Models.is_kindle_scriptlet(pkg)
    if not pkg then return false end
    if pkg.repo == Constants.REPO_KINDLEFORGE_NAME then return true end
    for _i, platform in ipairs(type(pkg.platforms) == "table" and pkg.platforms or {}) do
        platform = Util.trim(tostring(platform or "")):lower()
        if platform == "kindle" or platform == "kindleforge" then
            return true
        end
    end
    return false
end

function Models.filter_kindle_scriptlets(packages, show_kindle_scriptlets)
    if show_kindle_scriptlets then return packages or {} end
    local out = {}
    for _i, pkg in ipairs(packages or {}) do
        if not Models.is_kindle_scriptlet(pkg) then
            table.insert(out, pkg)
        end
    end
    return out
end

function Models.package_in_category(pkg, category)
    if not pkg or not category then
        return false
    end
    local package_category = normalize_category(pkg.category)
    if package_category == "screensavers" or package_category == "wallpapers" then
        return normalize_category(category.id) == package_category
    end
    if Models.is_kindle_scriptlet(pkg) then
        return is_kindle_scriptlets_category(category)
    end
    if is_kindle_scriptlets_category(category) then
        return false
    end
    local wanted = normalize_category(category.id)
    if package_category == wanted then
        return true
    end
    if type(pkg.tags) == "table" then
        for _i, tag in ipairs(pkg.tags) do
            if normalize_category(tag) == wanted then
                return true
            end
        end
    end
    return false
end

function Models.packages_in_category(packages, category)
    local out = {}
    for _i, pkg in ipairs(packages or {}) do
        if Models.package_in_category(pkg, category) then
            table.insert(out, pkg)
        end
    end
    return out
end

function Models.filter_packages_by_category(packages, category_id, show_kindle_scriptlets)
    if normalize_category(category_id) == "" then
        return packages or {}
    end
    local category = Models.category_for_id(category_id, show_kindle_scriptlets)
    if not category then
        return {}
    end
    return Models.packages_in_category(packages, category)
end

function Models.category_cards(packages, show_kindle_scriptlets)
    local cards = {}
    local categories = {}
    for _i, category in ipairs(Constants.CATEGORIES) do
        table.insert(categories, category)
    end
    if show_kindle_scriptlets then
        table.insert(categories, Constants.KINDLE_SCRIPTLETS_CATEGORY)
    end
    for _i, category in ipairs(categories) do
        local count = 0
        for _j, pkg in ipairs(packages or {}) do
            if Models.package_in_category(pkg, category) then
                count = count + 1
            end
        end
        table.insert(cards, {
            id = category.id,
            label = category.label,
            icon = category.icon,
            count = count,
        })
    end
    return cards
end

function Models.filter_categories(categories, query)
    query = Util.trim(query):lower()
    if query == "" then
        return categories or {}
    end
    local out = {}
    for _i, category in ipairs(categories or {}) do
        local hay = table.concat({
            tostring(category.id or ""),
            tostring(category.label or ""),
            tostring(I18n.dynamic(category.label) or ""),
        }, " "):lower()
        if hay:find(query, 1, true) then
            table.insert(out, category)
        end
    end
    return out
end

local function package_name(pkg)
    return I18n.dynamic_or(pkg and (pkg.name or pkg.id), ""):lower()
end

local function package_repo(pkg)
    return I18n.dynamic_or(pkg and pkg.repo, ""):lower()
end

local function package_stars_value(pkg)
    local stars = Util.trim(tostring(pkg and pkg.stars or ""))
    if stars == "" then
        return nil
    end
    return tonumber(stars)
end

local function package_installed_at(pkg)
    return tostring(pkg and pkg.installed_at or "")
end

local function package_published_at(pkg)
    return tostring(pkg and pkg.published_at or "")
end

local function normalized_published_at(pkg)
    local timestamp, _i, month, day = package_published_at(pkg):match(
        "^((%d%d%d%d)%-(%d%d)%-(%d%d)T%d%d:%d%d:%d%d)"
    )
    month, day = tonumber(month), tonumber(day)
    local month_days = { 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    if not month or month < 1 or month > 12 or not day or day < 1 or day > month_days[month] then
        return nil
    end
    return timestamp
end

local function compare_text(a, b)
    local an, bn = package_name(a), package_name(b)
    if an ~= bn then
        return an < bn
    end
    local ar, br = package_repo(a), package_repo(b)
    if ar ~= br then
        return ar < br
    end
    return tostring(a and a.id or "") < tostring(b and b.id or "")
end

function Models.sort_packages(packages, sort_key, kind, now)
    sort_key = sort_key or (kind == "search" and "published_at_desc" or "stars")
    local out, priority = {}, {}
    local cutoff, current
    if kind == "search" then
        now = tonumber(now) or os.time()
        cutoff = os.date("!%Y-%m-%dT%H:%M:%S", now - 7 * 24 * 60 * 60)
        current = os.date("!%Y-%m-%dT%H:%M:%S", now)
    end
    for _i, pkg in ipairs(packages or {}) do
        table.insert(out, pkg)
        if kind == "installed" then
            priority[pkg] = pkg.update_available == true and not pkg.update_ignored
        elseif kind == "search" then
            local published_at = normalized_published_at(pkg)
            priority[pkg] = pkg.installed == true and not pkg.update_ignored
                and published_at ~= nil and published_at >= cutoff and published_at <= current
        end
    end
    table.sort(out, function(a, b)
        if priority[a] ~= priority[b] then
            return priority[a]
        end
        if sort_key == "name" or sort_key == "name_asc" then
            return compare_text(a, b)
        elseif sort_key == "name_desc" then
            return compare_text(b, a)
        elseif sort_key == "count" then
            local ac, bc = tonumber(a.count) or 0, tonumber(b.count) or 0
            if ac ~= bc then return ac > bc end
            return compare_text(a, b)
        elseif sort_key == "repo" then
            local ar, br = package_repo(a), package_repo(b)
            if ar ~= br then
                return ar < br
            end
            return compare_text(a, b)
        elseif sort_key == "installed_at_desc" or sort_key == "installed_at_asc" then
            local aa, ba = package_installed_at(a), package_installed_at(b)
            if aa ~= ba then
                if sort_key == "installed_at_desc" then
                    return aa > ba
                end
                return aa < ba
            end
            return compare_text(a, b)
        elseif sort_key == "published_at_desc" or sort_key == "published_at_asc" then
            local aa, ba = package_published_at(a), package_published_at(b)
            if aa ~= ba then
                if aa == "" then return false end
                if ba == "" then return true end
                if sort_key == "published_at_asc" then
                    return aa < ba
                end
                return aa > ba
            end
            return compare_text(a, b)
        end
        local as, bs = package_stars_value(a), package_stars_value(b)
        if as and bs and as ~= bs then
            return as > bs
        end
        if as and not bs then
            return true
        end
        if bs and not as then
            return false
        end
        return compare_text(a, b)
    end)
    return out
end

local days_before_month = { 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 }

local function date_ordinal(year, month, day)
    local previous_year = year - 1
    local leap_days = math.floor(previous_year / 4) - math.floor(previous_year / 100) + math.floor(previous_year / 400)
    local leap_day = month > 2 and (year % 4 == 0 and (year % 100 ~= 0 or year % 400 == 0)) and 1 or 0
    return previous_year * 365 + leap_days + days_before_month[month] + day + leap_day
end

function Models.localized_date(value)
    value = tostring(value or "")
    local published_at = normalized_published_at({ published_at = value .. "T00:00:00Z" })
    if not published_at then return value end
    local year, month, day = published_at:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
    local locale = I18n.get_lang():match("^[^%.@]+") or "en"
    locale = locale:gsub("-", "_"):lower()
    -- Use the same date order as the ZenOS datetime widget.
    if locale == "en" or locale == "en_us" or locale == "c" or locale == "posix" then
        return string.format("%d/%d/%04d", tonumber(month), tonumber(day), tonumber(year))
    end
    return string.format("%02d/%02d/%04d", tonumber(day), tonumber(month), tonumber(year))
end

function Models.friendly_published_at(pkg, now)
    local published_at = normalized_published_at(pkg)
    if not published_at then
        return pkg and pkg.installed and pkg.update_available and not pkg.update_ignored and _("Update available") or ""
    end
    local year, month, day = published_at:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T")
    local current = os.date("!*t", tonumber(now) or os.time())
    local elapsed = date_ordinal(current.year, current.month, current.day)
        - date_ordinal(tonumber(year), tonumber(month), tonumber(day))
    if elapsed <= 0 then return _("Today") end
    if elapsed == 1 then return _("Yesterday") end
    return string.format(_("%d days ago"), elapsed)
end

function Models.sort_repos(repos, sort_key)
    local out = {}
    for _i, repo in ipairs(repos or {}) do
        table.insert(out, repo)
    end
    table.sort(out, function(a, b)
        local an = tostring(I18n.dynamic_or(a and a.name, "")):lower()
        local bn = tostring(I18n.dynamic_or(b and b.name, "")):lower()
        if an == bn then
            return tostring(a and a.url or "") < tostring(b and b.url or "")
        end
        if sort_key == "name_desc" then
            return an > bn
        end
        return an < bn
    end)
    return out
end

-- Build the single-file view of an installed patch: a shallow clone of the parent
-- patch package narrowed to one asset, so its name/title and modify actions target
-- that patch file rather than the parent package.
function Models.installed_patch_item(pkg, asset)
    local item = {}
    for key, value in pairs(pkg) do
        item[key] = value
    end
    item.name = asset
    item.patch_asset = asset
    item.installed_assets = { asset }
    item.installed = true

    if type(pkg.installed_asset_dates) == "table" then
        item.installed_at = pkg.installed_asset_dates[asset]
    end
    -- Drop the multi-asset list so the details view shows the patch itself, not the
    -- parent's per-file "Patches" tab.
    item.assets = nil
    return item
end

function Models.installed_icon_pack_item(pkg, asset)
    local item = Models.installed_patch_item(pkg, asset)
    item.name = pkg.name
    item.patch_asset = nil
    item.icon_pack_asset = asset
    if type(pkg.installed_asset_versions) == "table" then
        item.installed_version = pkg.installed_asset_versions[asset]
    end
    if type(pkg.installed_asset_updates) == "table" then
        item.update_available = pkg.installed_asset_updates[asset] == true
    end
    return item
end

function Models.installed_packages(packages)
    local out = {}
    for _j, pkg in ipairs(packages or {}) do
        if Models.is_patch_package(pkg) then
            for _i, asset in ipairs(pkg.installed_assets or {}) do
                if type(asset) == "string" and asset ~= "" then
                    table.insert(out, Models.installed_patch_item(pkg, asset))
                end
            end
        elseif Models.is_icon_pack_package(pkg) then
            for _i, asset in ipairs(pkg.installed_assets or {}) do
                if type(asset) == "string" and asset ~= "" then
                    table.insert(out, Models.installed_icon_pack_item(pkg, asset))
                end
            end
        elseif pkg.installed then
            table.insert(out, pkg)
        end
    end
    return out
end

function Models.visible_installed_packages(installed, category_id, folder_id, show_kindle_scriptlets)
    local visible = Models.filter_packages_by_category(installed, folder_id or category_id, show_kindle_scriptlets)
    if folder_id or (category_id and category_id ~= "") then return visible end
    local out = {}
    for _i, pkg in ipairs(visible) do
        if not Models.is_image_asset_package(pkg) then table.insert(out, pkg) end
    end
    return out
end

function Models.select_featured(packages)
    local featured = {}
    for index, pkg in ipairs(packages or {}) do
        if pkg.featured then
            table.insert(featured, { pkg = pkg, index = index })
        end
    end
    table.sort(featured, function(a, b)
        local a_order = tonumber(a.pkg.featured_order)
        local b_order = tonumber(b.pkg.featured_order)
        if a_order ~= nil and b_order ~= nil then
            if a_order ~= b_order then return a_order < b_order end
            return a.index < b.index
        end
        if a_order ~= nil then return true end
        if b_order ~= nil then return false end
        return a.index < b.index
    end)
    for index, item in ipairs(featured) do
        featured[index] = item.pkg
    end
    if #featured < 4 then
        for _i, id in ipairs(Constants.FEATURED_IDS) do
            local pkg = Models.find_package(packages, id)
            if pkg then
                table.insert(featured, pkg)
            end
            if #featured >= 4 then
                break
            end
        end
    end
    return featured
end

function Models.package_action_label(pkg)
    if Models.is_asset_collection_package(pkg) and not Models.is_installed_patch_item(pkg) and not pkg.icon_pack_asset then
        if type(pkg.installed_assets) == "table" and #pkg.installed_assets > 0 then
            return _("Modify")
        end
        return _("Get")
    end
    if pkg and pkg.installed then
        if pkg.update_available then
            return _("Update")
        end
        return _("Modify")
    end
    return _("Get")
end

function Models.is_patch_package(pkg)
    if not pkg then
        return false
    end
    return normalize_category(pkg.category) == "koreaderpatches"
end

function Models.is_icon_pack_package(pkg)
    return pkg and normalize_category(pkg.category) == "iconpacks" or false
end

function Models.is_asset_collection_package(pkg)
    return Models.is_patch_package(pkg) or Models.is_icon_pack_package(pkg)
end

function Models.asset_details_tab(pkg)
    if Models.is_patch_package(pkg) then return "patches" end
    if Models.is_icon_pack_package(pkg) then return "iconpacks" end
end

function Models.is_font_package(pkg)
    return pkg and normalize_category(pkg.category) == "fonts" or false
end

function Models.image_category_unavailable(category_id)
    return Constants.IMAGE_CATEGORIES_UNAVAILABLE == true
        and (category_id == "wallpapers" or category_id == "screensavers")
end

function Models.is_image_asset_package(pkg)
    if not pkg then return false end
    local category = normalize_category(pkg.category)
    return category == "wallpapers" or category == "screensavers"
end

function Models.is_direct_asset_package(pkg)
    if not pkg then return false end
    return Models.is_font_package(pkg) or Models.is_image_asset_package(pkg) or Models.is_icon_pack_package(pkg)
end

function Models.is_installed_patch_item(pkg)
    return Models.is_patch_package(pkg) and type(pkg.patch_asset) == "string" and pkg.patch_asset ~= ""
end

function Models.is_unmanaged_patch(pkg)
    return Models.is_installed_patch_item(pkg) and pkg.unmanaged_patch == true
end

local function github_repo_name(source)
    local repo = tostring(source or ""):match("^https?://github%.com/[^/]+/([^/%?#]+)")
    if repo then
        return repo:gsub("%.git$", "")
    end
    return nil
end

-- The package's upstream page (usually its GitHub repository) for reading
-- its docs on another device. Only http(s) URLs qualify.
function Models.package_source_url(pkg)
    if type(pkg) ~= "table" or type(pkg.source) ~= "string" then return nil end
    local url = Util.trim(pkg.source):gsub("/+$", "")
    if not url:lower():match("^https?://[^/%s]+") then return nil end
    if url:lower():match("^https?://github%.com/[^/]+/[^/]+%.git$") then
        url = url:sub(1, -5)
    end
    return url
end

function Models.package_display_name(pkg, fallback)
    if Models.is_installed_patch_item(pkg) then
        return pkg.patch_asset
    end
    if Models.is_patch_package(pkg) then
        local source_repo = github_repo_name(pkg.source)
        if source_repo and source_repo ~= "" then
            return source_repo
        end
        local repo = I18n.dynamic_or(pkg.repo, "")
        if repo ~= "" and repo ~= Constants.REPO_ZENLABS_NAME and repo ~= Constants.REPO_KINDLEFORGE_NAME then
            return repo
        end
    end
    return I18n.dynamic_or(pkg and (pkg.name or pkg.id), fallback or _("Package"))
end

function Models.installed_asset_set(pkg)
    local set = {}
    local list = pkg and pkg.installed_assets
    if type(list) == "table" then
        for _i, name in ipairs(list) do
            if type(name) == "string" and name ~= "" then
                set[name] = true
            end
        end
    end
    return set
end

function Models.patch_file_installed(pkg, asset)
    if not asset or asset == "" then
        return false
    end
    return Models.installed_asset_set(pkg)[asset] == true
end

function Models.package_assets(pkg)
    local assets = pkg and pkg.assets
    if type(assets) ~= "table" then
        return {}
    end
    local out = {}
    for _i, asset in ipairs(assets) do
        if type(asset) == "table" and asset.asset and asset.asset ~= "" then
            table.insert(out, asset)
        end
    end
    return out
end

function Models.has_version_history(pkg)
    return tostring(pkg and pkg.versions_url or ""):match("%S") ~= nil
end

function Models.has_readme(pkg)
    return tostring(pkg and pkg.readme_url or "") ~= ""
end

function Models.release_notes_url(pkg, allow_prerelease)
    if allow_prerelease and tostring(pkg and pkg.prerelease_notes_url or "") ~= "" then
        return pkg.prerelease_notes_url
    end
    return tostring(pkg and pkg.release_notes_url or "")
end

function Models.has_release_notes(pkg, allow_prerelease)
    return Models.release_notes_url(pkg, allow_prerelease) ~= ""
end

function Models.package_meta(pkg)
    local parts = {}
    if pkg and pkg.version and pkg.version ~= "" and pkg.version ~= "0.0.0" then
        local v = tostring(pkg.version):gsub("^[vV]", "")
        table.insert(parts, v:lower() == "source" and v or "v" .. v)
    end
    table.insert(parts, Models.repo_display_name(I18n.dynamic_or(pkg and pkg.repo, "?")))
    return table.concat(parts, " - ")
end

return Models
