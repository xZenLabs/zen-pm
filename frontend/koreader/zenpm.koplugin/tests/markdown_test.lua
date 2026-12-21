local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. package.path

local Markdown = require("ui/markdown")

local measured_image
local measured_image_max_height
local painted_image
local image_tap_callback
local shown_image_viewer
local painted_paragraphs = {}
local scheduled_callbacks = {}
local metrics_calls = 0
local face_size = 22
package.preload["gettext"] = function() return function(value) return value end end
package.preload["ui/widget/imageviewer"] = function()
    return {
        new = function(_i, options)
            options.onClose = function(self) self.closed = true end
            return options
        end,
    }
end
package.preload["ui/primitives"] = function()
    return {
        image_dimensions = function(file, _i, max_height)
            measured_image = file
            measured_image_max_height = max_height
            return 80, 40
        end,
        image_cropped = function(_i, file, _x, _y, w, h)
            painted_image = { file = file, w = w, h = h }
            return true
        end,
        hit = function(_i, _j, _k, _l, _m, callback) image_tap_callback = callback end,
        paragraph = function() end,
        rect = function() end,
        paragraph_metrics = function(_i, _j, role)
            metrics_calls = metrics_calls + 1
            return 1, role == "heading" and 26 or 20
        end,
        scrollable_paragraph = function(_i, text, _j, y, _k, _l, role, _m, opts)
            table.insert(painted_paragraphs, { text = text, y = y, role = role, bold = opts.bold })
        end,
    }
end
package.preload["ui/theme"] = function()
    return {
        scale = function(value) return value end,
        face = function(role) return role .. face_size end,
    }
end
package.preload["ui/uimanager"] = function()
    return {
        scheduleIn = function(_i, _j, callback) table.insert(scheduled_callbacks, callback) end,
        show = function(_i, widget) shown_image_viewer = widget end,
    }
end
local Renderer = require("ui/markdown_renderer")

Renderer.render({ app = { state = {} } }, {}, {
    { kind = "heading", level = 1, text = "v1.2.0-beta2" },
    { kind = "paragraph", role = "tiny", plain = true, text = "9/21/2026 (11 days ago)" },
}, "", "", 0, 0, 300, 100, 0)
assert(painted_paragraphs[1].role == "heading" and painted_paragraphs[1].bold)
assert(painted_paragraphs[2].role == "tiny" and not painted_paragraphs[2].bold)
assert(painted_paragraphs[2].text == "9/21/2026 (11 days ago)")
assert(painted_paragraphs[2].y > painted_paragraphs[1].y)

local function kinds(blocks)
    local out = {}
    for _i, block in ipairs(blocks) do
        table.insert(out, block.kind)
    end
    return table.concat(out, ",")
end

local tests = {
    {
        name = "README blocks",
        input = "# Title\n\nParagraph with *emphasis* and [link](docs/guide.md).\n\n- One\n- Two\n\n1. First\n2. Second\n\n> Quoted\n> text\n\n```lua\nprint('hello')\n```\n\n---",
        want = "heading,paragraph,list,list,quote,code,rule",
    },
    {
        name = "inline image",
        input = "Before ![Diagram](images/diagram.png) after",
        want = "paragraph,image,paragraph",
    },
    {
        name = "HTML image",
        input = "<p><img src=\"images/diagram.png\" alt=\"Diagram\"></p>",
        want = "image",
    },
    {
        name = "pipe table",
        input = "| Name | Value |\n| --- | --- |\n| One | Two |",
        want = "table",
    },
    {
        name = "image-only table",
        input = "| First | Second |\n| :---: | :---: |\n| ![First](https://example.com/first.png) | ![Second](https://example.com/second.png) |",
        want = "heading,image,heading,image",
    },
}

for _i, test in ipairs(tests) do
    local got = kinds(Markdown.parse(test.input))
    assert(got == test.want, test.name .. ": got " .. got .. ", want " .. test.want)
end

local code_blocks = Markdown.parse("```lua\n  print('hello')\n```")
assert(code_blocks[1].kind == "code" and code_blocks[1].text == "  print('hello')")

local table_blocks = Markdown.parse("Name | Value\n:--- | ---:\nOne | Two")
assert(table_blocks[1].kind == "table")
assert(table_blocks[1].header[1] == "Name" and table_blocks[1].rows[1][2] == "Two")

local badge_blocks = Markdown.parse([=[
[![Build](https://img.shields.io/badge/build-passing.svg)](https://example.com/build)
<img src="https://img.shields.io/badge/version-1.0.svg">
[![Discord][badge-discord]][link-discord]
[![AGPL Licence][badge-license]](LICENSE)
[![Custom][shield-image]][custom-link]

[badge-discord]: https://example.com/discord.svg
[badge-license]: https://example.com/license.svg
[shield-image]: https://img.shields.io/badge/custom-badge.svg
[link-discord]: https://example.com/discord
[custom-link]: https://example.com/custom

Kept
]=])
assert(#badge_blocks == 1 and badge_blocks[1].text == "Kept")

local zenos_blocks = Markdown.parse([[
<p>
  <a href="https://zen-labs.org/zen-os">Website</a> ·
  <a href="docs/installation.md">Installation guide</a>
</p>
]])
assert(#zenos_blocks == 1)
local zenos_text, zenos_links = Renderer.inline_text(zenos_blocks[1].text, "https://github.com/xZenLabs/zen-os/")
assert(zenos_text == "Website ·\n  Installation guide")
assert(#zenos_links == 2)
assert(zenos_links[1].url == "https://zen-labs.org/zen-os")
assert(zenos_links[2].url == "https://github.com/xZenLabs/zen-os/docs/installation.md")

assert(Markdown.resolve_url("https://repo.zen-labs.org/packages/demo/", "images/shot.png") == "https://repo.zen-labs.org/packages/demo/images/shot.png")
assert(Markdown.resolve_url("https://repo.zen-labs.org/packages/demo/", "../shared/logo.png") == "https://repo.zen-labs.org/packages/shared/logo.png")
assert(Markdown.resolve_url("https://repo.zen-labs.org/packages/demo/", "/assets/logo.png") == "https://repo.zen-labs.org/assets/logo.png")
assert(Markdown.resolve_url("https://repo.zen-labs.org/packages/demo/", "https://cdn.example/logo.png") == "https://cdn.example/logo.png")
assert(Markdown.base_url("https://repo.zen-labs.org/packages/demo/README.md?version=1") == "https://repo.zen-labs.org/packages/demo/")
assert(Markdown.public_image_base_url("https://github.com/xZenLabs/ZenUI") == "https://github.com/xZenLabs/ZenUI/raw/HEAD/")
assert(Markdown.source_base_url("https://github.com/xZenLabs/ZenUI.git") == "https://github.com/xZenLabs/ZenUI/")
assert(Markdown.resolve_url(Markdown.source_base_url("https://github.com/xZenLabs/ZenUI"), "docs/guide.md") == "https://github.com/xZenLabs/ZenUI/docs/guide.md")

local formatted = Renderer.inline_text("zen_ui.koplugin and _bold_", "")
assert(formatted:find("zen_ui.koplugin", 1, true))
assert(formatted ~= "zen_ui.koplugin and _bold_")

local linked, links = Renderer.inline_text(
    "Read [the docs](guide.md) or https://example.com/path.",
    "https://repo.example/demo/"
)
assert(linked == "Read the docs or https://example.com/path.")
assert(#links == 2)
assert(linked:sub(links[1].start_idx, links[1].end_idx) == "the docs")
assert(links[1].url == "https://repo.example/demo/guide.md")
assert(linked:sub(links[2].start_idx, links[2].end_idx) == "https://example.com/path")
assert(links[2].url == "https://example.com/path")

local html_linked, html_links = Renderer.inline_text(
    '<a href="https://example.com/html">HTML link</a> and <https://example.com/auto>',
    ""
)
assert(html_linked == "HTML link and https://example.com/auto")
assert(#html_links == 2)

local quoted, quoted_links = Renderer.inline_text("│ [quote](https://example.com/quote)", "")
assert(quoted == "│ quote")
assert(quoted_links[1].start_idx == 3 and quoted_links[1].end_idx == 7)

local queued_images = {}
local image_view = {
    app = {
        state = { show_readme_images = true },
        cached_image_file = function() return nil, false end,
        queue_readme_image = function(_i, url) table.insert(queued_images, url) end,
    },
}
Renderer.render(image_view, {}, {
    { kind = "image", alt = "First", url = "first.png" },
    { kind = "image", alt = "Second", url = "second.png" },
}, "", "https://repo.example/packages/demo/", 0, 0, 100, 100, 0)
assert(#queued_images == 1)
assert(queued_images[1] == "https://repo.example/packages/demo/first.png")

Renderer.render(image_view, {}, {
    { kind = "image", alt = "Preview", url = "/packages/readerbackdrop-test/preview" },
}, "", "https://www.readerbackdrop.com/", 0, 0, 100, 100, 0)
assert(queued_images[2] == "/packages/readerbackdrop-test/preview")

Renderer.render({
    app = {
        state = { show_readme_images = true },
        cached_image_file = function() return "wallpaper.jpg", false end,
    },
}, {}, {
    { kind = "image", alt = "Wallpaper", url = "wallpaper.jpg", max_height = 480 },
}, "", "https://repo.example/packages/demo/", 0, 0, 100, 0, 0)
assert(measured_image == "wallpaper.jpg" and measured_image_max_height == 480)
measured_image = nil

Renderer.render({
    app = {
        state = { show_readme_images = true },
        cached_image_file = function() return "wallpaper.jpg", false end,
    },
}, {}, {
    { kind = "image", alt = "Wallpaper", url = "wallpaper.jpg" },
}, "", "https://repo.example/packages/demo/", 0, 0, 100, 100, 0)
assert(image_tap_callback)
image_tap_callback()
assert(shown_image_viewer.file == "wallpaper.jpg")
assert(shown_image_viewer.fullscreen == true and shown_image_viewer.with_title_bar == false)
assert(shown_image_viewer:onTap() == true and shown_image_viewer.closed == true)
measured_image = nil

local prepared_file = os.tmpname()
local prepared_handle = assert(io.open(prepared_file, "w"))
prepared_handle:write("prepared image")
prepared_handle:close()
local prepared_ref = os.tmpname()

local managed_url = "https://repo.example/packages/demo/managed.png"
local managed_view = {
    app = {
        state = { page = "package_details", show_readme_images = true },
        cached_image_file = function() error("backend-managed images must not use the frontend cache") end,
        queue_readme_image = function() error("backend-managed images must not use the frontend queue") end,
        refresh = function() end,
    },
}
for _i, metadata in ipairs({ "\t1200\t600\tfalse", "\t1200\t600\ttrue", "\t1200\t600" }) do
    local ref_handle = assert(io.open(prepared_ref, "w"))
    ref_handle:write(prepared_file .. metadata .. "\n")
    ref_handle:close()
    painted_image = nil
    Renderer.render(managed_view, {}, {
        { kind = "image", alt = "Managed", url = "managed.png" },
    }, "", "https://repo.example/packages/demo/", 0, 0, 100, 100, 0, {
        [managed_url] = prepared_ref,
    })
    assert(painted_image and painted_image.file == prepared_file, "prepared image not rendered: " .. metadata)
    assert(painted_image.w == 100 and painted_image.h == 50)
    assert(measured_image == nil)
    assert(#scheduled_callbacks == 0)
end

local image_id = "1:" .. prepared_file
assert(managed_view._readme_visible_images[image_id])
for _i, case in ipairs({
    { scroll = 0, visible = true },
    { scroll = 10, visible = true },
    { scroll = 10, visible = true },
    { scroll = 50, visible = false },
}) do
    Renderer.render(managed_view, {}, {
        { kind = "image", alt = "Managed", url = "managed.png" },
    }, "", "https://repo.example/packages/demo/", 0, 0, 100, 100, case.scroll, {
        [managed_url] = prepared_ref,
    })
    assert((managed_view._readme_visible_images[image_id] == true) == case.visible)
end

local pending_ref = os.tmpname()
assert(os.remove(pending_ref))
Renderer.render(managed_view, {}, {
    { kind = "image", alt = "Pending", url = "pending.png" },
}, "", "https://repo.example/packages/demo/", 0, 0, 100, 100, 0, {
    ["https://repo.example/packages/demo/pending.png"] = pending_ref,
})
assert(#scheduled_callbacks == 1)
assert(next(managed_view._readme_visible_images) == nil, "pending images must not request a flash")

local pending_ref_2 = os.tmpname()
assert(os.remove(pending_ref_2))
local prepared_refreshes = 0
managed_view.app.refresh = function() prepared_refreshes = prepared_refreshes + 1 end
Renderer.render(managed_view, {}, {
    { kind = "image", alt = "Pending", url = "pending.png" },
    { kind = "image", alt = "Pending 2", url = "pending-2.png" },
}, "", "https://repo.example/packages/demo/", 0, 0, 100, 0, 0, {
    ["https://repo.example/packages/demo/pending.png"] = pending_ref,
    ["https://repo.example/packages/demo/pending-2.png"] = pending_ref_2,
})
assert(#scheduled_callbacks == 1)
local first_ref = assert(io.open(pending_ref, "w"))
first_ref:write(prepared_file .. "\t1200\t600\tfalse\n")
first_ref:close()
table.remove(scheduled_callbacks, 1)()
assert(prepared_refreshes == 0)
assert(#scheduled_callbacks == 1)
local second_ref = assert(io.open(pending_ref_2, "w"))
second_ref:write(prepared_file .. "\t1200\t600\ttrue\n")
second_ref:close()
table.remove(scheduled_callbacks, 1)()
assert(prepared_refreshes == 1)
assert(#scheduled_callbacks == 0)

assert(os.remove(prepared_ref))
assert(os.remove(prepared_file))
assert(os.remove(pending_ref))
assert(os.remove(pending_ref_2))

-- Paints reuse measurements: a page turn must not re-measure the whole document.
do
    local cell_rows = {}
    for row = 1, 50 do
        table.insert(cell_rows, { "16.0 ms", "—", row % 2 == 0 and "even" or "odd" })
    end
    local blocks = {
        { kind = "heading", level = 1, text = "v1.0.0" },
        { kind = "paragraph", text = "Notes" },
        { kind = "table", header = { "Scenario", "Time", "Parity" }, rows = cell_rows },
    }
    local view = { app = { state = {} } }
    metrics_calls = 0
    Renderer.render(view, {}, blocks, "", "", 0, 0, 300, 100, 0)
    -- Repeated cells are measured once: 3 header cells and 4 distinct body cells.
    assert(metrics_calls == 2 + 3 + 4, "first paint measured " .. metrics_calls)
    metrics_calls = 0
    local first_max = Renderer.render(view, {}, blocks, "", "", 0, 0, 300, 100, 0)
    local scrolled_max = Renderer.render(view, {}, blocks, "", "", 0, 0, 300, 100, 200)
    assert(metrics_calls == 0, "repaint re-measured " .. metrics_calls)
    assert(first_max > 0 and scrolled_max == first_max)

    Renderer.render(view, {}, blocks, "", "", 0, 0, 280, 100, 0)
    assert(metrics_calls == 2 + 3 + 4, "width change must re-measure")
    metrics_calls = 0
    face_size = 24
    Renderer.render(view, {}, blocks, "", "", 0, 0, 280, 100, 0)
    face_size = 22
    assert(metrics_calls == 2 + 3 + 4, "font change must re-measure")
end

-- Reusing measurements must not keep the previous view alive.
do
    local blocks = { { kind = "paragraph", text = "[link](guide.md)" } }
    local weak = setmetatable({}, { __mode = "v" })
    local function paint()
        local view = { app = { state = {} } }
        weak[1] = view
        Renderer.render(view, {}, blocks, "", "", 0, 0, 300, 100, 0)
    end
    paint()
    collectgarbage()
    assert(weak[1] == nil)
    paint()
end

-- An image that finishes downloading between paints of the same blocks is painted.
do
    local image_file
    local queued = {}
    local view = {
        app = {
            state = { show_readme_images = true },
            cached_image_file = function() return image_file, false end,
            queue_readme_image = function(_i, url) table.insert(queued, url) end,
        },
    }
    local blocks = {
        { kind = "paragraph", text = "Before" },
        { kind = "image", alt = "Shot", url = "shot.png" },
    }
    painted_image = nil
    Renderer.render(view, {}, blocks, "", "https://repo.example/", 0, 0, 100, 400, 0)
    assert(#queued == 1 and painted_image == nil)
    image_file = "shot.png"
    Renderer.render(view, {}, blocks, "", "https://repo.example/", 0, 0, 100, 400, 0)
    assert(painted_image and painted_image.file == "shot.png")
end

print("markdown tests passed")
