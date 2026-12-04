local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = assert(source:match("^(.*)/tests/[^/]+$"))
package.path = root .. "/?.lua;" .. package.path

local screen = {}
package.preload["device"] = function() return { screen = screen } end
local function use_factor(factor)
    screen.scaleBySize = function(_self, value) return math.ceil(value * factor) end
end

local Scale = require("ui/scale")

-- Sizes tuned through scaleBySize become screen-independent font sizes.
for _i, factor in ipairs({ 1, 1264 / 600, 3.1 }) do
    use_factor(factor)
    -- Same result as scaleBySize on the 1264 px reference panel.
    assert(Scale.font(10) == 22 and Scale.font(16) == 34 and Scale.font(18) == 38)
end
assert(Scale.font(0.1) == 1)

-- Pixel-derived sizes keep their reference-screen proportion.
use_factor(1264 / 600)
assert(Scale.font_from_tuned_px(14) == 14, "unchanged where it was tuned")
use_factor(1)
assert(Scale.font_from_tuned_px(14 * 600 / 1264) == 14)

-- Font:getFace scales its size argument, so a pixel size must be divided back first.
for _i, factor in ipairs({ 1, 1264 / 600, 2.12, 3.1 }) do
    use_factor(factor)
    for _j, px in ipairs({ 1, 12, 20, 25, 51 }) do
        assert(math.ceil(Scale.font_from_px(px) * factor) == px, "getFace must land on the requested pixels")
    end
end
use_factor(1)
assert(Scale.font_from_px(20) == 20)

-- Reference-screen pixel counts shrink on smaller screens.
assert(Scale.px(300) == 142 and Scale.px(1) == 1)
use_factor(1264 / 600)
assert(Scale.px(300) == 300)

-- Device pixels must stay out of Font:getFace calls.
local scanned = 0
for _i, dir in ipairs({ root, root .. "/ui" }) do
    local listing = assert(io.popen('ls "' .. dir .. '"'))
    for entry in listing:lines() do
        if entry:sub(-4) == ".lua" then
            local file = assert(io.open(dir .. "/" .. entry))
            local code = file:read("*a")
            file:close()
            scanned = scanned + 1
            for call in code:gmatch("getFace%s*(%b())") do
                assert(not (call:find("scaleBySize", 1, true) or call:find("Theme.scale", 1, true)
                    or call:find("font_scale", 1, true) or call:find("Scale.px", 1, true)),
                    entry .. " hands device pixels to getFace" .. call)
            end
        end
    end
    listing:close()
end
assert(scanned > 20)

print("scale tests passed")
