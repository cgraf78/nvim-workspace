-- Paths in shell text that begin with an expansion: `$(dirname "$0")/../lib/common.sh`.
--
-- This only reads text. It knows the few ways in which a script names its own folder, and
-- variables that are set to one of them. The caller finds out whether the file exists.
local M = {}

-- What a path is written with, without quotes and expansions.
local literal = "[%w._/+@-]"

-- A folder can be named through a variable that is named through another one.
local max_depth = 5

local own_names = {
  ["$0"] = true,
  ["${0}"] = true,
  ["$BASH_SOURCE"] = true,
  ["${BASH_SOURCE}"] = true,
  ["${BASH_SOURCE[0]}"] = true,
  ["${BASH_SOURCE[0]:-$0}"] = true,
}

local declarations =
  { declare = true, export = true, ["local"] = true, readonly = true, typeset = true }

local value_of

-- The text between double quotes, if they enclose all of it.
local function unquoted(text)
  return text:match('^"(.*)"$') or text
end

-- Whether an assignment can follow: nothing, or `local`, `declare -r` and so on.
local function is_declaration(text)
  local command, options = text:match("^%s*(%l*)%s*(.*)$")
  return (command == "" or declarations[command] == true) and options:match("^[-%a%s]*$") ~= nil
end

-- What the last assignment above `row` gives the variable.
local function variable(name, context, row, depth)
  if name == "HOME" then
    return vim.env.HOME
  end
  for number = row - 1, 1, -1 do
    local before, value = context.lines[number]:match("^(.-)%f[%w_]" .. name .. "=(.*)$")
    if before and is_declaration(before) then
      value = value:gsub("%s*||.*$", ""):gsub("%s*;.*$", ""):gsub("%s+#.*$", "")
      return value_of(unquoted(value), context, number, depth + 1)
    end
  end
  return nil
end

-- The folder that the expansion `text` stands for, or nil.
local function folder(text, context, row, depth)
  if depth > max_depth then
    return nil
  end

  local name = text:match("^%$([%a_][%w_]*)$") or text:match("^%${([%a_][%w_]*)}$")
  if name and name ~= "BASH_SOURCE" then
    return variable(name, context, row, depth)
  end

  local stripped = text:match("^(%${.+)%%/%*}$")
  if stripped then
    return own_names[stripped .. "}"] and vim.fs.dirname(context.file) or nil
  end

  local command = text:match("^%$(%b())$")
  command = command and vim.trim(command:sub(2, -2))
  if not command then
    return nil
  end
  local argument = command:match("^dirname%s+(.+)$")
  if argument then
    argument = unquoted((argument:gsub("^%-%-%s+", "")))
    return own_names[argument] and vim.fs.dirname(context.file) or nil
  end
  -- $(CDPATH='' cd -P -- "folder" && pwd -P)
  argument = command:gsub("^CDPATH=%S*%s+", ""):match("^cd%s+(.-)%s*&&%s*pwd[%s%-LP]*$")
  if argument then
    argument = argument:gsub("^%-[LP]%s+", ""):gsub("^%-%-%s+", "")
    return value_of(unquoted(argument), context, row, depth + 1)
  end
  return nil
end

-- The path that `text` stands for: an expansion and what is written behind it.
value_of = function(text, context, row, depth)
  if text:match("^/" .. literal .. "*$") then
    return text
  end
  local name, rest = text:match("^(%$[%a_][%w_]*)(.*)$")
  if not name then
    rest = text:match(literal .. "*$")
    name = text:sub(1, #text - #rest)
  end
  if rest ~= "" and not rest:match("^/" .. literal .. "*$") then
    return nil
  end
  local base = folder(name, context, row, depth)
  return base and base .. rest or nil
end

-- The last expansion in `text`, which ends there.
local function last_expansion(text)
  local close = text:sub(-1)
  local pair = close == ")" and "%$%b()$" or close == "}" and "%$%b{}$"
  if not pair then
    return nil
  end
  -- From the left, so that the outermost one is found.
  return text:match(pair)
end

--- The path at a position (row and column from 1) in the lines of the shell file `file`.
---
--- Returns the full path if the text says which folder is meant, or nil. Also returns what
--- is written behind the expansion, without `../` in front, or nil if that is no path.
function M.at(lines, row, column, file)
  local line = lines[row] or ""
  if not line:sub(column, column):match(literal) then
    return nil, nil
  end
  local first, last = column, column
  while first > 1 and line:sub(first - 1, first - 1):match(literal) do
    first = first - 1
  end
  while line:sub(last + 1, last + 1):match(literal) do
    last = last + 1
  end

  local before, written = line:sub(1, first - 1), line:sub(first, last)
  local expansion
  if before:sub(-1) == "$" then
    local name = written:match("^[%a_][%w_]*")
    -- On the name itself, the variable is meant and not the file.
    if not name or column < first + #name then
      return nil, nil
    end
    expansion, written = "$" .. name, written:sub(#name + 1)
  elseif before:sub(-2) == "${" then
    return nil, nil
  else
    -- Quotes can end before the literal part: "$dir"/common.sh
    expansion = last_expansion(before)
      or last_expansion((before:gsub('"$', "")))
      or before:match('(%$[%a_][%w_]*)"$')
  end

  local path
  if expansion and file ~= "" and written:match("^/[^/]") then
    local base = folder(expansion, { lines = lines, file = file }, row, 0)
    path = base and base .. written or nil
  end

  local tail = written
  if expansion then
    tail = tail:gsub("^/", "")
  end
  while tail:match("^%.%.?/") do
    tail = tail:gsub("^%.%.?/", "")
  end
  return path, tail:match("^[^/].*/[^/]+$") and tail or nil
end

return M
