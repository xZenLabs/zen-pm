-- Fails when Lua code uses `_` as a variable.
--
-- In the plugin `_` is gettext: `local _ = require("gettext")`. A loop such as
-- `for _, value in ipairs(list)` or a parameter named `_` hides it for the code
-- inside, where `_("text")` then calls a number or a table. A value that is
-- not needed is named `_i`, `_j` and so on instead.
--
-- LuaCheck cannot enforce this: it drops every unused-variable and shadowing
-- warning for the name `_` before the rules in .luacheckrc are applied.
--
-- Usage: lua scripts/check-lua-underscore.lua <file or directory>...
-- Runs on Lua 5.1 and LuaJIT, with no modules to install.

local MESSAGE = "'_' is gettext and must not be used as a variable; name an unused value '_i', '_j', ..."

-- tokenize returns the tokens of a Lua source as { text, kind, line, column },
-- where kind is "name", "string", "number" or "symbol". Comments are skipped.
local function tokenize(source)
    local tokens = {}
    local position, line, line_start = 1, 1, 1
    local length = #source

    -- advance moves past source[position .. stop], counting its lines.
    local function advance(stop)
        local from = position
        while true do
            local newline = source:find("\n", from, true)
            if not newline or newline > stop then
                break
            end
            line = line + 1
            line_start = newline + 1
            from = newline + 1
        end
        position = stop + 1
    end

    -- long_bracket_end returns where the long bracket opening at start ends,
    -- or nil when start does not open one.
    local function long_bracket_end(start)
        local level = source:match("^%[(=*)%[", start)
        if not level then
            return nil
        end
        return select(2, source:find("]" .. level .. "]", start, true)) or length
    end

    while position <= length do
        local char = source:sub(position, position)
        local start_line, start_column = line, position - line_start + 1
        local kind, stop

        if char:find("%s") then
            stop = position
        elseif source:find("^%-%-", position) then
            stop = long_bracket_end(position + 2)
            if not stop then
                stop = (source:find("\n", position, true) or length + 1) - 1
            end
        elseif char == "[" and long_bracket_end(position) then
            kind, stop = "string", long_bracket_end(position)
        elseif char == '"' or char == "'" then
            kind, stop = "string", position + 1
            while stop <= length do
                local current = source:sub(stop, stop)
                if current == "\\" then
                    stop = stop + 1
                elseif current == char or current == "\n" then
                    break
                end
                stop = stop + 1
            end
            stop = math.min(stop, length)
        elseif char:find("[%a_]") then
            kind = "name"
            stop = select(2, source:find("^[%w_]+", position))
        elseif source:find("^%.?%d", position) then
            kind = "number"
            stop = select(2, source:find("^%.?%d[%w.]*", position))
            -- The sign of an exponent, as in 1e-5, belongs to the number.
            if source:find("^[eEpP][+-]%d", stop) then
                stop = select(2, source:find("^[+-]%d[%w.]*", stop + 1))
            end
        else
            kind = "symbol"
            stop = position
            if source:find("^[=~<>]=", position) then
                stop = position + 1
            end
        end

        if kind then
            tokens[#tokens + 1] = {
                text = source:sub(position, stop),
                kind = kind,
                line = start_line,
                column = start_column,
            }
        end
        advance(stop)
    end
    return tokens
end

-- check returns the tokens where `_` is something other than gettext being
-- imported or called.
local function check(source)
    local found = {}
    local tokens = tokenize(source)
    for index, token in ipairs(tokens) do
        if token.kind == "name" and token.text == "_" then
            local before = tokens[index - 1] or {}
            local after = tokens[index + 1] or {}
            local value = tokens[index + 2] or {}
            local imported = before.text == "local" and after.text == "=" and value.text == "require"
            local called = before.text ~= "function"
                and (after.text == "(" or after.text == "{" or after.kind == "string")
            if not imported and not called then
                found[#found + 1] = token
            end
        end
    end
    return found
end

-- lua_files returns the .lua files at or below path.
local function lua_files(path)
    local files = {}
    local quoted = "'" .. path:gsub("'", "'\\''") .. "'"
    local handle = assert(io.popen("find " .. quoted .. " -type f -name '*.lua' | sort"))
    for file in handle:lines() do
        files[#files + 1] = file
    end
    handle:close()
    return files
end

if #arg == 0 then
    io.stderr:write("Usage: lua scripts/check-lua-underscore.lua <file or directory>...\n")
    os.exit(2)
end

local checked, total = 0, 0
for index = 1, #arg do
    local files = lua_files(arg[index])
    if #files == 0 then
        io.stderr:write("No Lua files found in " .. arg[index] .. "\n")
        os.exit(2)
    end
    for _i, file in ipairs(files) do
        local handle = assert(io.open(file, "rb"))
        local source = handle:read("*a")
        handle:close()
        checked = checked + 1
        for _j, token in ipairs(check(source)) do
            total = total + 1
            print(string.format("%s:%d:%d: %s", file, token.line, token.column, MESSAGE))
        end
    end
end

if total > 0 then
    print(string.format("%d use%s of '_' as a variable", total, total == 1 and "" or "s"))
    os.exit(1)
end
print(string.format("'_' is only gettext in %d file%s", checked, checked == 1 and "" or "s"))
