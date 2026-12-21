local ImageViewer = require("ui/widget/imageviewer")
local Markdown = require("ui/markdown")
local P = require("ui/primitives")
local Theme = require("ui/theme")
local _ = require("gettext")
local UIManager = require("ui/uimanager")
local Util = require("zenpm_util")
local ok_logger, logger = pcall(require, "logger")

local Renderer = {}

local PTF_HEADER = "\u{FFF1}"
local PTF_BOLD_START = "\u{FFF2}"
local PTF_BOLD_END = "\u{FFF3}"
local LINK_START = "\30"
local LINK_END = "\31"
local PREPARED_IMAGE_POLL_SECONDS = 0.2
local PREPARED_IMAGE_POLL_LIMIT = 150

local function log_image(view, url, status, detail)
    if not (ok_logger and logger and logger.info) then return end
    view._readme_image_status = view._readme_image_status or {}
    local value = status .. ":" .. tostring(detail or "")
    if view._readme_image_status[url] == value then return end
    view._readme_image_status[url] = value
    logger.info("ZenPM README image " .. status .. " " .. url .. (detail and " " .. detail or ""))
end

local function strip_html(value)
    value = tostring(value or ""):gsub("<!%-%-.-%-%->", "")
    return value:gsub("<[^>]->", "")
end

local function underscore_emphasis(value, marker, bold)
    local output = {}
    local position = 1
    while position <= #value do
        local start = value:find(marker, position, true)
        if not start then
            table.insert(output, value:sub(position))
            break
        end

        local before = start == 1 and "" or value:sub(start - 1, start - 1)
        local ending = value:find(marker, start + #marker, true)
        if before:match("[%w]") or not ending then
            table.insert(output, value:sub(position, start + #marker - 1))
            position = start + #marker
        else
            local text = value:sub(start + #marker, ending - 1)
            local after = value:sub(ending + #marker, ending + #marker)
            if text == "" or text:match("^%s") or text:match("%s$") or after:match("[%w]") then
                table.insert(output, value:sub(position, start + #marker - 1))
                position = start + #marker
            else
                table.insert(output, value:sub(position, start - 1))
                table.insert(output, bold(text))
                position = ending + #marker
            end
        end
    end
    return table.concat(output)
end

local function visible_length(value)
    value = tostring(value or "")
        :gsub(PTF_HEADER, "")
        :gsub(PTF_BOLD_START, "")
        :gsub(PTF_BOLD_END, "")
    local _i, count = value:gsub("[^\128-\191]", "")
    return count
end

local function trim_url_punctuation(value)
    local url = value
    local suffix = ""
    while url ~= "" do
        local last = url:sub(-1)
        local trim = last:match("[%.,;:!%?\"']") ~= nil or last == "]" or last == "}"
        if last == ")" then
            local _i, opens = url:gsub("%(", "")
            local _j, closes = url:gsub("%)", "")
            trim = closes > opens
        end
        if not trim then break end
        suffix = last .. suffix
        url = url:sub(1, -2)
    end
    return url, suffix
end

function Renderer.inline_text(value, base_url, plain)
    if plain then
        return tostring(value or ""), {}
    end
    value = tostring(value or "")
    value = value:gsub("<[aA]%s+([^>]*)>(.-)</[aA]>", function(attributes, label)
        local target = attributes:match("[hH][rR][eE][fF]%s*=%s*\"([^\"]+)\"")
            or attributes:match("[hH][rR][eE][fF]%s*=%s*'([^']+)'")
        return target and ("[" .. strip_html(label) .. "](" .. target .. ")") or label
    end)
    value = value:gsub("<(https?://[^>]+)>", "%1")
    value = strip_html(value)

    local link_values = {}
    local function placeholder(label, url)
        table.insert(link_values, { label = label, url = url })
        return LINK_START .. tostring(#link_values) .. LINK_END
    end
    value = value:gsub("%[([^%]]+)%]%(([^%)]+)%)", function(label, target)
        local url = Markdown.resolve_url(base_url, target:match("^%s*([^%s]+)") or target)
        return placeholder(label, url)
    end)
    value = value:gsub("(https?://[^%s<>]+)", function(candidate)
        local url, suffix = trim_url_punctuation(candidate)
        return placeholder(url, url) .. suffix
    end)
    value = value:gsub(LINK_START .. "(%d+)" .. LINK_END, function(index)
        local link = link_values[tonumber(index)]
        return LINK_START .. index .. ":" .. link.label .. LINK_END
    end)
    value = value:gsub("`([^`]+)`", "%1")
    local formatted = false
    local function bold(text)
        formatted = true
        return PTF_BOLD_START .. text .. PTF_BOLD_END
    end
    value = value:gsub("%*%*%*([^*]+)%*%*%*", bold)
    value = value:gsub("%*%*([^*]+)%*%*", bold)
    value = underscore_emphasis(value, "__", bold)
    value = value:gsub("%*([^*]+)%*", bold)
    value = underscore_emphasis(value, "_", bold)

    local output = {}
    local links = {}
    local position = 1
    local visible = 0
    while position <= #value do
        local first, last, index = value:find(LINK_START .. "(%d+):", position)
        if not first then
            local text = value:sub(position)
            table.insert(output, text)
            break
        end
        local text = value:sub(position, first - 1)
        table.insert(output, text)
        visible = visible + visible_length(text)
        local closing = value:find(LINK_END, last + 1, true)
        if not closing then
            table.insert(output, value:sub(first))
            break
        end
        local label = value:sub(last + 1, closing - 1)
        local start_idx = visible + 1
        table.insert(output, label)
        visible = visible + visible_length(label)
        if visible >= start_idx then
            table.insert(links, {
                start_idx = start_idx,
                end_idx = visible,
                url = link_values[tonumber(index)].url,
            })
        end
        position = closing + 1
    end
    value = table.concat(output)
    return formatted and PTF_HEADER .. value or value, links
end

-- Measured text and table entries, reused while the block, width, link base and font stay
-- the same, so scrolling does not re-measure the whole document (benchmark tables in
-- release notes reach thousands of cells). Image entries are rebuilt on every paint
-- because their files arrive after the first paint.
local measured_blocks = setmetatable({}, { __mode = "k" })

local function block_role(block)
    if block.kind == "heading" then
        return block.level == 1 and "heading" or "small"
    elseif block.kind == "code" or block.kind == "table" then
        return "mono"
    end
    return block.role or "small"
end

local function text_entry(block, base_url, width)
    local role = block_role(block)
    local opts = {}
    local pad = 0
    local source = block.text
    if block.kind == "quote" then
        source = "│ " .. tostring(source or ""):gsub("\n", "\n│ ")
    end
    local text, links = Renderer.inline_text(source, base_url, block.plain or block.kind == "code")
    if block.kind == "heading" then
        opts.bold = true
    elseif block.kind == "code" then
        pad = Theme.scale(8)
        opts.line_height = 0.1
    end
    local text_width = math.max(1, width - pad * 2)
    local lines, line_height = P.paragraph_metrics(text, text_width, role, opts)
    return {
        kind = block.kind == "code" and "code" or "text",
        text = text,
        role = role,
        opts = opts,
        h = math.max(line_height, lines * line_height) + pad * 2,
        line_height = line_height,
        pad = pad,
        links = links,
    }
end

local function fallback_text_entry(text, width)
    local lines, line_height = P.paragraph_metrics(text, width, "small")
    return {
        kind = "text",
        text = text,
        role = "small",
        opts = {},
        h = math.max(line_height, lines * line_height),
        line_height = line_height,
    }
end

local function prepared_image_file(ref)
    local file = io.open(tostring(ref or ""), "r")
    if not file then
        return nil, false, true
    end
    local value = Util.trim(file:read("*l") or "")
    file:close()
    if value == "failed" then
        return nil, true, false
    end
    -- Newer refs append a transparency flag after the dimensions.
    local path, width, height = (value .. "\t"):match("^([^\t]+)\t(%d+)\t(%d+)\t")
    path = path or value
    if path ~= "" and Util.path_exists(path) then
        return path, false, false, tonumber(width), tonumber(height)
    end
    return nil, false, true
end

local function prepared_image_dimensions(width, height, max_width, max_height)
    if not width or not height or width <= 0 or height <= 0 then return nil end
    local scale = math.min(1, max_width / width, max_height / height)
    return math.max(1, math.floor(width * scale + 0.5)),
        math.max(1, math.floor(height * scale + 0.5))
end

local function queue_prepared_image_poll(view, ref)
    local state = view._readme_image_poll
    if not state then
        state = { refs = {}, attempts = 0, scheduled = false, changed = false }
        view._readme_image_poll = state
    end
    state.refs[ref] = true
    if state.scheduled then return end

    local poll
    poll = function()
        state.scheduled = true
        UIManager:scheduleIn(PREPARED_IMAGE_POLL_SECONDS, function()
            state.scheduled = false
            if view.app.state.page and view.app.state.page ~= "package_details" then
                state.refs = {}
                state.attempts = 0
                state.changed = false
                return
            end
            state.attempts = state.attempts + 1
            local changed = false
            local pending = false
            for pending_ref in pairs(state.refs) do
                local _i, _j, is_pending = prepared_image_file(pending_ref)
                if is_pending then
                    pending = true
                else
                    state.refs[pending_ref] = nil
                    changed = true
                end
            end
            state.changed = state.changed or changed
            if pending and state.attempts < PREPARED_IMAGE_POLL_LIMIT then
                poll()
            else
                state.refs = {}
                state.attempts = 0
                if state.changed then
                    state.changed = false
                    view.app:refresh()
                end
            end
        end)
    end
    poll()
end

-- cell_heights memoizes cell measurements for one layout pass: benchmark tables repeat
-- the same cells ("—", "16.0 ms") hundreds of times.
local function table_row(cells, base_url, column_width, bold, cell_heights)
    local row = { cells = {}, bold = bold }
    local row_height = 1
    for _i, cell in ipairs(cells) do
        local text, links = Renderer.inline_text(cell, base_url)
        local key = column_width .. (bold and "b" or "n") .. text
        local cell_height = cell_heights[key]
        if not cell_height then
            local lines, line_height = P.paragraph_metrics(text, column_width, "mono", { bold = bold, line_height = 0.1 })
            cell_height = math.max(line_height, lines * line_height)
            cell_heights[key] = cell_height
        end
        row_height = math.max(row_height, cell_height)
        table.insert(row.cells, { text = text, links = links })
    end
    row.h = row_height
    return row
end

local function table_entry(block, base_url, width, cell_heights)
    local column_count = #block.header
    local column_gap = Theme.scale(7)
    local column_width = math.max(1, math.floor((width - column_gap * (column_count - 1)) / column_count))
    local rows = { table_row(block.header, base_url, column_width, true, cell_heights) }
    for _i, cells in ipairs(block.rows) do
        table.insert(rows, table_row(cells, base_url, column_width, false, cell_heights))
    end

    local rule_h = Theme.scale(1)
    local total = Theme.scale(2)
    for index, row in ipairs(rows) do
        row.offset = total
        total = total + row.h
        if index < #rows then total = total + rule_h end
    end
    return {
        kind = "table",
        rows = rows,
        column_width = column_width,
        column_gap = column_gap,
        rule_h = rule_h,
        h = total + Theme.scale(2),
    }
end

local function measured_entry(block, base_url, width, cell_heights)
    local face = Theme.face(block_role(block))
    local cached = measured_blocks[block]
    if cached and cached.width == width and cached.base_url == base_url and cached.face == face then
        return cached.entry
    end
    local entry
    if block.kind == "table" then
        entry = table_entry(block, base_url, width, cell_heights)
    else
        entry = text_entry(block, base_url, width)
    end
    measured_blocks[block] = { width = width, base_url = base_url, face = face, entry = entry }
    return entry
end

local function image_entry(view, block, image_base_url, width, image_refs)
    if not view.app.state.show_readme_images then
        local text = block.alt ~= "" and string.format(_("[Image: %s]"), block.alt) or _("[Image]")
        return fallback_text_entry(text, width)
    end
    local url = tostring(block.url or ""):match("^/packages/[^/]+/preview$")
        and block.url or Markdown.resolve_url(image_base_url, block.url)
    if not url:match("^https://") and not url:match("^/packages/[^/]+/preview$") then
        log_image(view, block.url, "skipped", "resolved=" .. url)
        return fallback_text_entry(block.alt ~= "" and block.alt or block.url, width)
    end
    local ref = type(image_refs) == "table" and image_refs[url] or nil
    local file, failed, backend_pending, prepared_width, prepared_height
    if type(ref) == "string" and ref ~= "" then
        file, failed, backend_pending, prepared_width, prepared_height = prepared_image_file(ref)
        if backend_pending then
            log_image(view, url, "preparing")
            queue_prepared_image_poll(view, ref)
        end
    else
        file, failed = view.app:cached_image_file(url)
    end
    if failed then
        log_image(view, url, "unavailable")
        return fallback_text_entry(block.alt ~= "" and block.alt or url, width)
    end
    if not file then
        return {
            kind = "image_pending",
            url = url,
            alt = block.alt,
            h = Theme.scale(150),
            backend_managed = backend_pending,
        }
    end
    local max_height = block.max_height or Theme.scale(240)
    local image_w, image_h = prepared_image_dimensions(
        prepared_width, prepared_height, width, max_height)
    if not image_w then
        image_w, image_h = P.image_dimensions(file, width, max_height)
    end
    if not image_w then
        log_image(view, url, "unreadable", "file=" .. file)
        return fallback_text_entry(block.alt ~= "" and block.alt or url, width)
    end
    log_image(view, url, "ready", string.format("file=%s size=%dx%d", file, image_w, image_h))
    return { kind = "image", file = file, alt = block.alt, w = image_w, h = image_h }
end

function Renderer.render(view, bb, blocks, base_url, image_base_url, x, y, width, height, scroll, image_refs)
    local gap = Theme.scale(10)
    local layout = {}
    local cell_heights = {}
    for _i, block in ipairs(blocks) do
        if block.kind == "rule" then
            table.insert(layout, { kind = "rule", h = Theme.scale(1) })
        elseif block.kind == "image" then
            table.insert(layout, image_entry(view, block, image_base_url, width, image_refs))
        else
            table.insert(layout, measured_entry(block, base_url, width, cell_heights))
        end
    end

    local total = 0
    for index, entry in ipairs(layout) do
        entry.offset = total
        total = total + entry.h
        if index < #layout then total = total + gap end
    end

    scroll = scroll or 0
    local visible_images = {}
    for entry_index, entry in ipairs(layout) do
        local entry_y = y + entry.offset - scroll
        local visible_y = math.max(y, entry_y)
        local visible_bottom = math.min(y + height, entry_y + entry.h)
        local visible_h = visible_bottom - visible_y
        if visible_h > 0 then
            if entry.kind == "rule" then
                P.rect(bb, x, visible_y, width, visible_h, Theme.soft)
            elseif entry.kind == "image_pending" then
                if not entry.backend_managed then
                    log_image(view, entry.url, "queued")
                    view.app:queue_readme_image(entry.url)
                end
                if entry.alt and entry.alt ~= "" then
                    P.paragraph(bb, entry.alt, x, visible_y, width, visible_h, "small", { color = Theme.muted })
                end
            elseif entry.kind == "image" then
                local source_y = visible_y - entry_y
                if P.image_cropped(bb, entry.file, x, visible_y, entry.w, visible_h, entry.h, source_y, { is_icon = false }) then
                    visible_images[entry_index .. ":" .. entry.file] = true
                    log_image(view, entry.file, "painted")
                    P.hit(view, x, visible_y, entry.w, visible_h, function()
                        local viewer = ImageViewer:new{
                            file = entry.file,
                            fullscreen = true,
                            with_title_bar = false,
                        }
                        viewer.onTap = function(viewer_self)
                            viewer_self:onClose()
                            return true
                        end
                        UIManager:show(viewer)
                    end, "readme-image:" .. entry.file)
                elseif entry.alt and entry.alt ~= "" then
                    log_image(view, entry.file, "paint-failed")
                    P.paragraph(bb, entry.alt, x, visible_y, width, visible_h, "small")
                end
            elseif entry.kind == "code" then
                P.box(bb, x, visible_y, width, visible_h, { border = false, background = Theme.soft, radius = false })
                P.rect(bb, x, visible_y, Theme.scale(3), visible_h, Theme.muted)

                local text_top = entry_y + entry.pad
                local text_bottom = entry_y + entry.h - entry.pad
                local text_y = math.max(visible_y, text_top)
                local text_h = math.min(visible_bottom, text_bottom) - text_y
                if entry_y + entry.h > y + height then
                    text_h = text_h - entry.line_height
                end
                if text_h >= entry.line_height then
                    P.scrollable_paragraph(
                        bb,
                        entry.text,
                        x + entry.pad,
                        text_y,
                        width - entry.pad * 2,
                        text_h,
                        entry.role,
                        math.max(0, text_y - text_top),
                        entry.opts
                    )
                end
            elseif entry.kind == "table" then
                for index, row in ipairs(entry.rows) do
                    local row_y = entry_y + row.offset
                    if row_y >= y and row_y + row.h <= y + height then
                        if index == 1 then
                            P.rect(bb, x, row_y, width, row.h, Theme.soft)
                        end
                        for cell_index, cell in ipairs(row.cells) do
                            local cell_x = x + (cell_index - 1) * (entry.column_width + entry.column_gap)
                            P.paragraph(bb, cell.text, cell_x, row_y, entry.column_width, row.h, "mono", {
                                bold = row.bold,
                                line_height = 0.1,
                                links = cell.links,
                                link_view = view,
                                link_callback = function(url) view.app:open_external_link(url) end,
                            })
                        end
                        if index < #entry.rows then
                            P.rect(bb, x, row_y + row.h, width, entry.rule_h, Theme.soft)
                        end
                    end
                end
            else
                local text_h = visible_h
                if entry_y + entry.h > y + height then
                    text_h = text_h - entry.line_height
                end
                if text_h < entry.line_height then
                    goto next_entry
                end
                local opts = {}
                for key, value in pairs(entry.opts) do opts[key] = value end
                opts.links = entry.links
                opts.link_view = view
                opts.link_callback = function(url) view.app:open_external_link(url) end
                P.scrollable_paragraph(bb, entry.text, x, visible_y, width, text_h, entry.role, visible_y - entry_y, opts)
            end
        end
        ::next_entry::
    end
    view._readme_visible_images = visible_images
    return math.max(0, total - height)
end

return Renderer
