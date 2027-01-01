local M = {}

local list = require("nvim_workspace.core.list")
local lsp = require("nvim_workspace.core.lsp")
local server_answer = require("nvim_workspace.core.answer")
local shell_path = require("nvim_workspace.core.shell_path")
local uv = require("nvim_workspace.core.uv")

-- How long a function that has to return waits for the list of libraries.
local library_timeout_ms = 3000

local definition_method = "textDocument/definition"

local default_shell_filetypes = {
  bash = true,
  sh = true,
  zsh = true,
}

local default_config = {
  notify_title = "navigation",
  path_first_filetypes = default_shell_filetypes,
  shell_filetypes = default_shell_filetypes,
  shell_module = "nvim_workspace.shell",
  prefer_shell_for_home_paths = true,
  -- The program of the server, by file type, where something else than vim.lsp.enable()
  -- starts it.
  server_programs = {},
  -- Go to a window that shows the file already.
  reuse_win = false,
  -- Shows several definitions, as `on_list` of vim.lsp.buf.definition(). Quickfix without.
  on_list = nil,
}

local function copy_set(value, fallback)
  local source = type(value) == "table" and value or fallback
  local result = {}
  for key, item in pairs(source or {}) do
    if type(key) == "number" then
      result[item] = true
    elseif item then
      result[key] = true
    end
  end
  return result
end

local function config()
  local raw = require("nvim_workspace.config").get().navigation or {}
  return {
    notify_title = raw.notify_title or default_config.notify_title,
    path_first_filetypes = copy_set(raw.path_first_filetypes, default_config.path_first_filetypes),
    shell_filetypes = copy_set(raw.shell_filetypes, default_config.shell_filetypes),
    shell_module = raw.shell_module or default_config.shell_module,
    prefer_shell_for_home_paths = raw.prefer_shell_for_home_paths ~= false,
    server_programs = raw.server_programs or default_config.server_programs,
    reuse_win = raw.reuse_win == true,
    on_list = raw.on_list,
  }
end

local function notify(message, level)
  vim.notify(message, level or vim.log.levels.WARN, { title = config().notify_title })
end

local function supports_method(client, bufnr, method)
  if type(client.supports_method) == "function" then
    -- Neovim 0.10 expects an opts table, while newer releases accept that form
    -- for compatibility and prefer a numeric buffer. Try the shared form first,
    -- then accommodate custom wrappers that implement only the newer signature.
    local ok, supported = pcall(client.supports_method, client, method, { bufnr = bufnr })
    if not ok then
      ok, supported = pcall(client.supports_method, client, method, bufnr)
    end
    if ok then
      return supported == true
    end
  end

  return client.server_capabilities and client.server_capabilities.definitionProvider == true
end

local function definition_clients(bufnr)
  return vim.tbl_filter(function(client)
    return supports_method(client, bufnr, definition_method)
  end, lsp.get_clients({ bufnr = bufnr }))
end

function M.has_lsp_definition(bufnr)
  return #definition_clients(bufnr or vim.api.nvim_get_current_buf()) > 0
end

local function shell_identifier(symbol)
  return type(symbol) == "string" and symbol:match("^[A-Za-z_][A-Za-z0-9_]*$") ~= nil
end

local function regex_escape(value)
  return (value:gsub("([^%w_])", "\\%1"))
end

local function join(dir, path)
  return (dir:gsub("/$", "")) .. "/" .. path
end

local function absolute(path)
  return path:match("^/") or path:match("^%a:[/\\]")
end

local function exists(path)
  return vim.fn.filereadable(path) == 1 or vim.fn.isdirectory(path) == 1
end

local function normalize_existing_path(path)
  return (vim.fn.fnamemodify(path, ":p"):gsub("/+$", ""))
end

local function expand_home_ref(path)
  local home = vim.env.HOME
  if type(home) ~= "string" or home == "" then
    return path
  end

  if path == "~" or path == "$HOME" or path == "${HOME}" then
    return home
  end

  local suffix = path:match("^~/(.+)$")
  if suffix then
    return join(home, suffix)
  end

  suffix = path:match("^%$HOME/(.+)$")
  if suffix then
    return join(home, suffix)
  end

  suffix = path:match("^%${HOME}/(.+)$")
  if suffix then
    return join(home, suffix)
  end

  return path
end

local function path_like(path)
  if type(path) ~= "string" or path == "" then
    return false
  end

  return absolute(path)
    or path:match("^~/?")
    or path:match("^%$HOME/?")
    or path:match("^%${HOME}/?")
    or path:match("^%.%.?/")
    or path:find("/", 1, true) ~= nil
    or path:find("\\", 1, true) ~= nil
    or path:match("^%.[%w_-]")
    or path:match("%.[%w_+-]+$")
end

local function path_variants(path)
  local variants = { { path = path, line = 1, col = 0 } }
  local base, line, col = path:match("^(.+):(%d+):(%d+)$")
  if base then
    variants[#variants + 1] = { path = base, line = tonumber(line) or 1, col = tonumber(col) or 0 }
  end

  base, line = path:match("^(.+):(%d+)$")
  if base then
    variants[#variants + 1] = { path = base, line = tonumber(line) or 1, col = 0 }
  end

  return variants
end

local function cursor_token(bufnr)
  local win = vim.fn.bufwinid(bufnr)
  if win == -1 then
    return nil
  end

  local cursor = vim.api.nvim_win_get_cursor(win)
  local line = vim.api.nvim_buf_get_lines(bufnr, cursor[1] - 1, cursor[1], false)[1] or ""
  if line == "" then
    return nil
  end

  local col = math.min(cursor[2] + 1, #line)
  local start = col
  while start > 1 and not line:sub(start - 1, start - 1):match("%s") do
    start = start - 1
  end

  local finish = col
  while finish <= #line and not line:sub(finish, finish):match("%s") do
    finish = finish + 1
  end

  local token = line:sub(start, finish - 1)
  token = token:gsub("^[\"'`]+", ""):gsub("[,\"'`;]+$", "")
  return token ~= "" and token or nil
end

-- The places where `path`, as written in the buffer, can be.
local function candidates_for(path, bufnr)
  path = expand_home_ref(path)
  if absolute(path) then
    return { path }
  end

  local candidates = {}
  local current = vim.api.nvim_buf_get_name(bufnr)
  if current ~= "" then
    candidates[#candidates + 1] = join(vim.fn.fnamemodify(current, ":h"), path)
  end
  candidates[#candidates + 1] = join(vim.fn.getcwd(), path)
  return candidates
end

local function shell_filetype(bufnr)
  return config().shell_filetypes[vim.bo[bufnr].filetype] == true
end

-- What a shell file names at the cursor with an expansion in front: the full path, and the
-- part that is written out. Nil for what the text does not say. It is a guess where a
-- directive names the file for the language server: then `guess` asks for it.
local function shell_path_at_cursor(bufnr, guess)
  local win = vim.fn.bufwinid(bufnr)
  if win == -1 or not shell_filetype(bufnr) then
    return nil, nil
  end
  local cursor = vim.api.nvim_win_get_cursor(win)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, cursor[1], false)
  if not guess and shell_path.has_directive(lines, cursor[1]) then
    return nil, nil
  end
  return shell_path.at(lines, cursor[1], cursor[2] + 1, vim.api.nvim_buf_get_name(bufnr))
end

-- The path-like texts at the cursor, each with the line and column written behind it.
local function references_at_cursor(bufnr, guess)
  local references, seen = {}, {}
  local path = shell_path_at_cursor(bufnr, guess)
  if path then
    -- Before `<cfile>`, which takes the part behind the expansion for an absolute path.
    references[1] = { path = path, line = 1, col = 0 }
  end
  for _, raw in ipairs({ cursor_token(bufnr), vim.fn.expand("<cfile>") }) do
    if type(raw) == "string" and raw ~= "" and not seen[raw] then
      seen[raw] = true
      for _, variant in ipairs(path_variants(raw)) do
        if path_like(variant.path) then
          references[#references + 1] = variant
        end
      end
    end
  end
  return references
end

-- The first of these texts that names something. `may_look` says by path whether it can be
-- looked at. Where that is nil, nobody knows yet: returns nil and that path.
local function location_at_cursor(bufnr, may_look, guess)
  for _, reference in ipairs(references_at_cursor(bufnr, guess)) do
    for _, candidate in ipairs(candidates_for(reference.path, bufnr)) do
      local allowed = not may_look or may_look[candidate]
      if allowed == nil then
        return nil, candidate
      end
      if allowed and exists(candidate) then
        return {
          path = normalize_existing_path(candidate),
          line = math.max(reference.line or 1, 1),
          col = math.max(reference.col or 0, 0),
        }
      end
    end
  end

  return nil
end

function M.file_location_at_cursor(bufnr)
  return (location_at_cursor(bufnr or vim.api.nvim_get_current_buf(), nil, true))
end

-- Whether something else than a file has its place in this window: a terminal or the list of
-- a plugin. A page of the help leads to the next one. A window can also be bound to its buffer.
local function is_special(win)
  local kind = vim.bo[vim.api.nvim_win_get_buf(win)].buftype
  local ok, bound = pcall(function()
    return vim.wo[win].winfixbuf
  end)
  return not vim.tbl_contains({ "", "acwrite", "help" }, kind) or ok and bound
end

-- The window to show a buffer in, where `shows(bufnr)` tells which one it is, and whether it
-- is new.
local function window_for(shows, win)
  if shows(vim.api.nvim_win_get_buf(win)) then
    return win
  end
  local tab = vim.api.nvim_tabpage_list_wins(vim.api.nvim_win_get_tabpage(win))
  if config().reuse_win then
    for _, other in ipairs(vim.list_extend(vim.deepcopy(tab), vim.api.nvim_list_wins())) do
      if vim.fn.win_gettype(other) == "" and shows(vim.api.nvim_win_get_buf(other)) then
        return other
      end
    end
  end
  if not is_special(win) then
    return win
  end
  for _, other in ipairs(vim.list_extend({ vim.fn.win_getid(vim.fn.winnr("#")) }, tab)) do
    if other ~= 0 and vim.fn.win_gettype(other) == "" and not is_special(other) then
      return other
    end
  end
  vim.cmd("new")
  return vim.api.nvim_get_current_win(), true
end

-- Leave the cursor in the window `win` for a place that `go()` opens, so that Ctrl-O and
-- Ctrl-T lead back.
local function leave(win, shows, go)
  local from = vim.fn.getpos(".")
  from[1] = vim.api.nvim_win_get_buf(win)
  local tagname = vim.fn.expand("<cword>")
  vim.cmd("normal! m'")
  local function place()
    local here = vim.api.nvim_get_current_win()
    return { here, vim.api.nvim_win_get_buf(here), vim.api.nvim_win_get_cursor(here) }
  end
  local before = place()
  local window, is_new = window_for(shows, win)
  vim.api.nvim_set_current_win(window)
  local ok, err = pcall(go, window)
  if
    is_new
    and vim.api.nvim_win_is_valid(window)
    and vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(window)) == ""
  then
    -- The file did not open, for example because it is open in another Neovim.
    vim.api.nvim_win_close(window, true)
    vim.api.nvim_set_current_win(win)
  end
  if tagname ~= "" and vim.api.nvim_win_is_valid(win) and not vim.deep_equal(place(), before) then
    vim.fn.settagstack(win, { items = { { tagname = tagname, from = from } } }, "t")
  end
  assert(ok, err)
end

-- Edit exactly this path: a name is no pattern.
local function edit_path(path)
  vim.cmd({ cmd = "edit", args = { path }, magic = { file = false, bar = false } })
end

local function edit_location(location)
  if vim.fn.isdirectory(location.path) == 1 then
    edit_path(location.path)
    return true
  end

  local current = vim.api.nvim_buf_get_name(0)
  if
    location.path == current
    or (current ~= "" and uv.fs_realpath(location.path) == uv.fs_realpath(current))
  then
    -- Opening it again would fail with unsaved changes. The file on disk, where the line
    -- comes from, can be longer than the text here.
    vim.cmd("normal! m'")
  else
    -- After the question about a swap file, the file is open and there is an error as well.
    local ok, err = pcall(edit_path, location.path)
    assert(ok or vim.api.nvim_buf_get_name(0) ~= current, err)
  end
  local line = math.min(location.line, vim.api.nvim_buf_line_count(0))
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  vim.cmd("normal! ^zv")
  if location.col > 0 then
    pcall(vim.api.nvim_win_set_cursor, 0, { location.line, location.col - 1 })
  end
  return true
end

-- What a key does with a location: as edit_location(), from the place of the cursor.
local function jump_to(location)
  local real = uv.fs_realpath(location.path)
  leave(vim.api.nvim_get_current_win(), function(bufnr)
    -- Only the names: the file of another window can be on a mount that does not answer.
    local name = vim.api.nvim_buf_get_name(bufnr)
    return name ~= "" and (name == location.path or name == real)
  end, function()
    edit_location(location)
  end)
end

function M.goto_file_at_cursor(bufnr)
  local location = M.file_location_at_cursor(bufnr)
  if not location then
    return false
  end

  return edit_location(location)
end

local function shell_definition_pattern(symbol)
  return "^[[:space:]]*(function[[:space:]]+)?"
    .. regex_escape(symbol)
    .. "([[:space:]]*\\(\\))?[[:space:]]*\\{"
end

-- rg also ends with an error when it could not read one of the folders. What it has found
-- in the others counts.
local function rg_matches(output)
  -- A file that two of the search paths contain is reported twice. It is still only one
  -- definition, which the caller can go to.
  local matches, seen = {}, {}
  for line in output:gmatch("[^\n]+") do
    local ok, item = pcall(vim.json.decode, line)
    if ok and item.type == "match" and item.data then
      local path = item.data.path and item.data.path.text
      local submatch = item.data.submatches and item.data.submatches[1]
      local lnum = item.data.line_number or 1
      local key = path and path .. ":" .. lnum
      if key and submatch and not seen[key] then
        seen[key] = true
        matches[#matches + 1] = {
          path = path,
          line = lnum,
          col = (submatch.start or 0) + 1,
          -- Inside an `if`, mostly: what to use when the real function is missing.
          indented = ((item.data.lines or {}).text or ""):match("^%s") ~= nil,
        }
      end
    end
  end
  return matches
end

local function shell_policy()
  local module = config().shell_module
  if type(module) ~= "string" or module == "" then
    return nil
  end

  local ok, policy = pcall(require, module)
  if ok and type(policy) == "table" then
    return policy
  end
  return nil
end

-- What to search for the definition of a shell function: the arguments for rg, and
-- `index_root` if that must not run because the repository is too large. Nil if there
-- is nothing to search. `libraries` are the paths and globs for the later search in the
-- rest of HOME.
local function shell_search(symbol, bufnr, libraries)
  if not shell_identifier(symbol) then
    return nil
  end

  local path = vim.api.nvim_buf_get_name(bufnr)
  if path == "" then
    return nil
  end

  local policy = shell_policy()
  if not policy or type(policy.search_paths_for) ~= "function" then
    return nil
  end

  local search_paths, globs, root
  if libraries then
    search_paths, globs = libraries.paths, libraries.globs
  else
    search_paths, globs, root = policy.search_paths_for(path)
  end
  if type(search_paths) ~= "table" or #search_paths == 0 then
    return nil
  end

  -- A few folders of a large root are fine, all of it is not.
  root = root or search_paths[1]
  if #search_paths == 1 and search_paths[1] == root then
    if require("nvim_workspace.core.workspace").is_large_repo(root) then
      return { index_root = root, globs = globs or {} }
    end
  end

  -- Shell fallback must use the exact bounded workspace handed to bashls.
  -- Otherwise "go to definition" can accidentally scan all of HOME while the
  -- language server is intentionally limited to a small shell-owned subset.
  local args = {
    "rg",
    "--json",
    "--hidden",
    "--regexp",
    shell_definition_pattern(symbol),
  }
  if libraries then
    -- Files in the folders of HOME can be links.
    args[#args + 1] = "--follow"
  end
  if not globs then
    -- Folders of HOME. An example in a text is no definition.
    vim.list_extend(args, { "--glob", "!*.md" })
  end
  for _, glob in ipairs(globs or {}) do
    args[#args + 1] = "--glob"
    args[#args + 1] = glob
  end
  return { args = vim.list_extend(args, search_paths) }
end

-- The paths and globs of the rest of HOME: `done(libraries)`, with nil if there are none.
local function find_libraries(bufnr, done)
  local policy = shell_policy()
  local path = vim.api.nvim_buf_get_name(bufnr)
  if path == "" or not policy or type(policy.search_paths_for) ~= "function" then
    done(nil)
    return
  end
  local _, _, _, wider = policy.search_paths_for(path)
  if type(wider) ~= "function" then
    done(nil)
    return
  end
  wider(function(paths, globs)
    done(type(paths) == "table" and #paths > 0 and { paths = paths, globs = globs } or nil)
  end)
end

local function shell_locations(symbol, bufnr, libraries)
  local search = shell_search(symbol, bufnr, libraries)
  if not search or not search.args or vim.fn.executable("rg") ~= 1 then
    return {}
  end

  local output = vim.fn.system(search.args)
  return rg_matches(output)
end

-- The same in the rest of HOME.
local function library_locations(symbol, bufnr)
  local answered, libraries = false, nil
  find_libraries(bufnr, function(found)
    answered, libraries = true, found
  end)
  vim.wait(library_timeout_ms, function()
    return answered
  end, 5)
  return libraries and shell_locations(symbol, bufnr, libraries) or {}
end

--- All definitions of a shell function, found while the editor waits. Finds nothing in
--- a repository that is too large to search.
function M.shell_locations(symbol, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local locations = shell_locations(symbol, bufnr)
  return #locations > 0 and locations or library_locations(symbol, bufnr)
end

-- Whether `text` begins the definition of `symbol`, as shell_definition_pattern() says.
local function defines(symbol, text)
  text = text:gsub("^%s+", "")
  local rest = text:match("^function%s+(.*)$") or text
  if rest:sub(1, #symbol) ~= symbol then
    return false
  end
  rest = rest:sub(#symbol + 1)
  return rest:match("^%s*{") ~= nil or rest:match("^%s*%(%)%s*{") ~= nil
end

local function matches_globs(path, globs)
  local name = vim.fs.basename(path)
  for _, glob in ipairs(globs) do
    if vim.fn.match(name, vim.fn.glob2regpat(glob)) >= 0 then
      return true
    end
  end
  return #globs == 0
end

-- Ask the text sources of the grep picker, which search an index. They look for plain
-- text and stop after a number of hits, so ask for the usual ways to write a definition.
local function search_index(symbol, search, done)
  local sources = require("nvim_workspace.picker.grep").sources
  local texts = { symbol .. "()", symbol .. " ()", "function " .. symbol, symbol .. " {" }
  local locations, seen, handles = {}, {}, {}
  local open, stopped = 1, false

  local function one_done()
    open = open - 1
    if open == 0 and not stopped then
      done(locations)
    end
  end

  local function add(lines)
    for _, line in ipairs(lines or {}) do
      local path, lnum, text = line:match("^(.-):(%d+):%d+:(.*)$")
      if path and defines(symbol, text) and matches_globs(path, search.globs) then
        local key = path .. ":" .. lnum
        if not seen[key] then
          seen[key] = true
          locations[#locations + 1] = { path = path, line = tonumber(lnum), col = 1 }
        end
      end
    end
  end

  for _, source in ipairs(sources) do
    for _, text in ipairs(texts) do
      open = open + 1
      local finished = false
      local function answer(lines, opts)
        vim.schedule(function()
          if stopped or finished then
            return
          end
          add(lines)
          if not (opts and opts.partial) then
            finished = true
            one_done()
          end
        end)
      end
      local ok, handle = pcall(source.run, text, answer, search.index_root, {
        status = function() end,
      })
      if ok then
        handles[#handles + 1] = handle
      else
        answer({})
      end
    end
  end
  vim.schedule(one_done)

  return function()
    stopped = true
    for _, handle in ipairs(handles) do
      require("nvim_workspace.picker.scope").cancel_handle(handle)
    end
  end
end

-- Find all definitions in the background: `done(locations, too_large)`. Returns a
-- function that gives up.
local function find_shell_locations(symbol, bufnr, done, libraries)
  local search = shell_search(symbol, bufnr, libraries)
  if search and search.index_root then
    return search_index(symbol, search, function(locations)
      done(locations, #locations == 0)
    end)
  end
  if not search or vim.fn.executable("rg") ~= 1 then
    done({})
    return function() end
  end

  -- Neovim 0.9 has only this one.
  if not vim.system then
    local output = vim.fn.system(search.args)
    done(rg_matches(output))
    return function() end
  end

  local stopped = false
  local process = vim.system(search.args, { text = true }, function(result)
    vim.schedule(function()
      if not stopped then
        done(rg_matches(result.signal == 0 and result.stdout or ""))
      end
    end)
  end)
  return function()
    stopped = true
    process:kill("sigterm")
  end
end

-- The same in the rest of HOME.
local function find_library_locations(symbol, bufnr, done)
  local stopped, answered, stop = false, false, nil
  find_libraries(bufnr, function(libraries)
    if stopped or answered then
      return
    end
    answered = true
    if libraries then
      stop = find_shell_locations(symbol, bufnr, done, libraries)
    else
      done({})
    end
  end)
  return function()
    stopped = true
    if stop then
      stop()
    end
  end
end

-- The lines of the buffer that define the function.
local function lines_defining(symbol, bufnr)
  local lines = {}
  if shell_identifier(symbol) then
    for number, text in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
      if text:find(symbol, 1, true) and defines(symbol, text) then
        lines[#lines + 1] = number
      end
    end
  end
  return lines
end

-- Whether the word at the cursor is the name of a variable: `$name`, `${name`, `name=`.
local function on_variable(bufnr)
  local cursor = vim.api.nvim_win_get_cursor(0)
  local line = vim.api.nvim_buf_get_lines(bufnr, cursor[1] - 1, cursor[1], false)[1] or ""
  local first = cursor[2] + 1
  if not line:sub(first, first):match("[%w_]") then
    return false
  end
  while line:sub(first - 1, first - 1):match("[%w_]") do
    first = first - 1
  end
  local before, word = line:sub(1, first - 1), line:match("^[%w_]+", first)
  local after = line:sub(first + #word)
  return before:match("%$$") ~= nil
    or before:match("%${[#!]?$") ~= nil
    or (after:match("^%+?=") ~= nil and before:match("[%w/.:-]$") == nil)
end

-- The definition in the file that the buffer names, as a shell file names the libraries
-- that it loads. A library can have copies, so the longest end of a path counts. Nil if
-- two are named equally.
local function named_location(locations, bufnr)
  local text = table.concat(vim.api.nvim_buf_get_lines(bufnr or 0, 0, -1, false), "\n")
  local best, longest, tied = nil, 0, false
  for _, location in ipairs(locations) do
    local length, tail = 0, nil
    local parts = vim.split(location.path, "/", { plain = true, trimempty = true })
    for index = #parts, 1, -1 do
      tail = tail and parts[index] .. "/" .. tail or parts[index]
      -- After the start of a word it would be another name.
      if not text:find("%f[%w_.-]" .. vim.pesc(tail) .. "%f[^%w_.-]") then
        break
      end
      length = length + 1
    end
    -- One word without an extension can be anything.
    if length == 1 and not parts[#parts]:find("%.%a+$") then
      length = 0
    end
    if length > longest then
      best, longest, tied = location, length, false
    elseif length == longest then
      tied = true
    end
  end
  return not tied and best or nil
end

-- The one definition to go to, or nil and "multiple" or "missing". "fallbacks" means that
-- all of them are indented, so that the real one can be in a file not searched yet.
local function choose_location(locations, bufnr)
  if #locations == 1 then
    return locations[1]
  end
  if #locations == 0 then
    return nil, "missing"
  end

  local current = vim.api.nvim_buf_get_name(bufnr or 0)
  local current_matches = vim.tbl_filter(function(location)
    return location.path == current
  end, locations)
  if #current_matches == 1 then
    return current_matches[1]
  end

  -- Prefer non-test paths when fixtures duplicate real shell functions.
  -- This keeps fallback navigation useful in source trees with test copies
  -- while still returning "multiple" for genuinely ambiguous production code.
  local non_test_matches = vim.tbl_filter(function(location)
    return not location.path:match("/tests?/")
  end, locations)
  if #non_test_matches == 1 then
    return non_test_matches[1]
  end
  if #current_matches > 0 or #non_test_matches == 0 then
    return nil, "multiple"
  end

  local real = vim.tbl_filter(function(location)
    return not location.indented
  end, non_test_matches)
  if #real == 1 then
    return real[1]
  end
  if #real > 1 then
    local named = named_location(real, bufnr)
    if named then
      return named
    end
  end
  return nil, #real == 0 and "fallbacks" or "multiple"
end

function M.shell_location(symbol, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local own = lines_defining(symbol, bufnr)
  if #own == 1 then
    return { path = vim.api.nvim_buf_get_name(bufnr), line = own[1], col = 1 }
  end
  local locations = M.shell_locations(symbol, bufnr)
  local location, reason = choose_location(locations, bufnr)
  if reason == "fallbacks" then
    location = choose_location(vim.list_extend(library_locations(symbol, bufnr), locations), bufnr)
    reason = not location and "multiple" or nil
  end
  return location, reason
end

function M.goto_shell_definition(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not shell_filetype(bufnr) then
    return false
  end

  local symbol = vim.fn.expand("<cword>")
  local location, reason = M.shell_location(symbol, bufnr)
  if not location then
    if reason == "multiple" then
      notify("multiple shell definitions found for " .. symbol)
    end
    return false
  end

  return edit_location(location)
end

local function prefer_shell_definition(bufnr)
  if not shell_filetype(bufnr) or not config().prefer_shell_for_home_paths then
    return false
  end

  local policy = shell_policy()
  if type(policy) ~= "table" or type(policy.is_home_shell_path) ~= "function" then
    return false
  end

  local ok, result = pcall(policy.is_home_shell_path, vim.api.nvim_buf_get_name(bufnr))
  return ok and result == true
end

local function result_locations(result)
  if not result then
    return {}
  end

  -- LSP definition responses are either one Location/LocationLink or a list.
  -- Normalize here so the dispatcher can distinguish "empty result" from
  -- "server found something" without using vim.lsp.buf.definition()'s terminal
  -- notification path.
  if list.islist(result) then
    return result
  end

  return { result }
end

local function lsp_items(results)
  local items, seen = {}, {}
  for client_id, response in pairs(results or {}) do
    local client = vim.lsp.get_client_by_id(client_id)
    local encoding = client and client.offset_encoding or "utf-16"
    local ok, converted = pcall(
      vim.lsp.util.locations_to_items,
      result_locations(response and response.result),
      encoding
    )
    for _, item in ipairs(ok and converted or {}) do
      -- Two servers can know the same definition.
      local key = ("%s:%s:%s"):format(item.filename or item.bufnr, item.lnum, item.col)
      if not seen[key] then
        seen[key] = true
        items[#items + 1] = item
      end
    end
  end
  return items
end

-- The request of one key.
local function definition_request(win, bufnr)
  local request = {}

  -- Query LSP directly instead of calling vim.lsp.buf.definition(). The built-in
  -- helper notifies and stops on empty results, while this dispatcher can still
  -- try path and shell-symbol fallbacks for valid but server-missed symbols.
  function request.send(done)
    local function params(client)
      return vim.lsp.util.make_position_params(win, client and client.offset_encoding)
    end
    -- Neovim before 0.11 takes only one position for all servers.
    local each = vim.fn.has("nvim-0.11") == 1
    vim.lsp.buf_request_all(bufnr, definition_method, each and params or params(), done)
  end

  -- Preserve the default Neovim ergonomics even though the module cannot call
  -- vim.lsp.buf.definition() directly: single locations jump immediately,
  -- multiple locations open a list, and tag/jump state remains useful.
  function request.jump(results)
    local items = lsp_items(results)
    if #items ~= 1 then
      local title = "LSP locations"
      if config().on_list then
        config().on_list({
          title = title,
          items = items,
          context = { bufnr = bufnr, method = definition_method },
        })
        return
      end
      vim.fn.setqflist({}, " ", { title = title, items = items })
      vim.cmd("botright copen")
      return
    end

    local item = items[1]
    local target = item.bufnr or vim.fn.bufadd(item.filename)
    vim.bo[target].buflisted = true
    leave(win, function(shown)
      return shown == target
    end, function(window)
      vim.api.nvim_win_set_buf(window, target)
      local last = vim.api.nvim_buf_line_count(target)
      vim.api.nvim_win_set_cursor(
        window,
        { math.min(item.lnum, last), math.max((item.col or 1) - 1, 0) }
      )
    end)
    pcall(vim.cmd, "normal! zv")
  end

  return request
end

-- The files that the steps of `goto` look at for this position, and those that they may
-- not need: a relative text means a file in the current directory only if there is none
-- beside the file.
local function files_to_look_at(bufnr, guess)
  local needed, optional = {}, {}
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name ~= "" and vim.bo[bufnr].buftype == "" and shell_filetype(bufnr) then
    needed[1] = name
  end
  for _, reference in ipairs(references_at_cursor(bufnr, guess)) do
    local candidates = candidates_for(reference.path, bufnr)
    needed[#needed + 1] = candidates[1]
    optional[#optional + 1] = candidates[2]
  end
  return needed, optional
end

-- Ways to go on after something slow: `start(done)`, then `finish(answer)`. See
-- in_key_press() and in_background().
--
-- A macro is not typed by someone who waits, and its next keys are meant for the place
-- where this one leads. They end the wait only after `ready.quiet_ms`.
local function in_macro(start, what, finish)
  local same, answer = require("nvim_workspace.core.ready").wait(start, what)
  if same then
    finish(answer)
  end
end

-- Look at `paths`, and hardly wait for those in `optional`. `finish` gets the set of those
-- that have answered.
local function look(continue, paths, optional, finish)
  local ready = require("nvim_workspace.core.ready")
  local answered = ready.known(paths, optional)
  if answered then
    finish(answered)
    return
  end
  continue(function(done)
    -- The wait ends first, and says so.
    return ready.ask(paths, done, ready.limit_ms + 1000, optional)
  end, "Looking at the file", finish)
end

-- Go to the only library that ends with the path at the cursor, or call `missing`. A file
-- can name a library from a folder that only the caller knows, or through a variable.
local function go_to_library(continue, bufnr, missing, guess)
  local _, written = shell_path_at_cursor(bufnr, guess)
  if not written then
    missing()
    return
  end
  continue(
    function(done)
      find_libraries(bufnr, function(libraries)
        done(libraries and libraries.paths or {})
      end)
      return function() end
    end,
    "Searching for " .. written,
    function(paths)
      local ending = "/" .. written
      local match, several
      for _, path in ipairs(paths) do
        if path:sub(-#ending) == ending and path ~= match then
          match, several = path, match ~= nil
        end
      end
      if match and not several then
        jump_to({ path = match, line = 1, col = 0 })
      else
        missing()
      end
    end
  )
end

-- Go to the file that the text at the cursor names, or call `missing`. `guess` is for
-- after the language server, see shell_path_at_cursor().
local function go_to_file(continue, bufnr, missing, guess)
  local may_look = {}
  local function try(paths, optional)
    look(continue, paths, optional, function(answered)
      for path in pairs(answered) do
        may_look[path] = true
      end
      -- Waited for, and still no answer.
      for _, path in ipairs(paths) do
        may_look[path] = may_look[path] or false
      end
      local location, unknown = location_at_cursor(bufnr, may_look, guess)
      if location then
        jump_to(location)
      elseif unknown then
        try({ unknown })
      else
        go_to_library(continue, bufnr, missing, guess)
      end
    end)
  end
  try(files_to_look_at(bufnr, guess))
end

-- Stops what goes on in the background for the last key.
local stop_background = function() end

-- Not what the mouse does after a click.
local function is_key(typed)
  local name = typed and typed ~= "" and vim.fn.keytrans(typed) or ""
  return name ~= ""
    and not name:find("Mouse")
    and not name:find("Release>")
    and not name:find("Drag>")
    and not name:find("ScrollWheel")
    and name ~= "<Ignore>"
end

local typed_keys = vim.api.nvim_create_namespace("nvim_workspace_navigation")

-- Say after a moment that `what` is still going on, and call `give_up` when it takes too
-- long. Returns a function that ends this.
local function tell(what, give_up)
  local ready = require("nvim_workspace.core.ready")
  local noticed, timer = false, assert(uv.new_timer())
  local function close()
    if timer:is_closing() then
      return
    end
    timer:close()
    -- A command line is where the message was, and has replaced it.
    if noticed and vim.fn.mode() ~= "c" then
      vim.api.nvim_echo({ { "" } }, false, {})
    end
  end
  timer:start(
    ready.notice_ms,
    ready.limit_ms - ready.notice_ms,
    vim.schedule_wrap(function()
      if timer:is_closing() then
        return
      end
      if noticed then
        give_up()
        vim.notify(what .. ": no answer", vim.log.levels.WARN, { title = "Workspace" })
        return
      end
      noticed = true
      vim.api.nvim_echo({ { what .. " ..." } }, false, {})
      vim.cmd.redraw()
    end)
  )
  return close
end

-- What takes longer than a key press may. Let the user go on, and stop when they do. With
-- `telling`, messages say what takes long. Also returns a function that says whether the
-- user is still where they were.
local function in_background(win, bufnr, telling)
  local cursor = vim.api.nvim_win_get_cursor(win)
  local tick, mode = vim.api.nvim_buf_get_changedtick(bufnr), vim.fn.mode(1)
  local function still_there()
    return vim.api.nvim_win_is_valid(win)
      and vim.fn.mode(1) == mode
      and vim.api.nvim_get_current_win() == win
      and vim.api.nvim_win_get_buf(win) == bufnr
      and vim.api.nvim_buf_get_changedtick(bufnr) == tick
      and vim.deep_equal(vim.api.nvim_win_get_cursor(win), cursor)
  end

  return function(start, what, finish)
    stop_background()
    local group = vim.api.nvim_create_augroup("nvim_workspace_navigation", { clear = true })
    local stop, stopped
    local told = function() end
    local function finished()
      stopped = true
      told()
      stop_background = function() end
      vim.on_key(nil, typed_keys)
      pcall(vim.api.nvim_del_augroup_by_id, group)
    end
    stop_background = function()
      finished()
      if stop then
        stop()
      end
    end
    local function check()
      if not stopped and not still_there() then
        stop_background()
      end
    end
    vim.api.nvim_create_autocmd({ "CursorMoved", "TextChanged" }, {
      group = group,
      callback = check,
    })
    vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
      group = group,
      -- Later: plugins go to another window for a moment.
      callback = vim.schedule_wrap(check),
    })
    -- Whatever the cursor does: back in Normal mode, it can be where it was. A plugin can do
    -- the same in another file.
    vim.api.nvim_create_autocmd({ "InsertEnter", "ModeChanged", "BufWritePre" }, {
      group = group,
      callback = function(args)
        if args.buf == bufnr then
          stop_background()
        end
      end,
    })
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = group,
      callback = function()
        stop_background()
      end,
    })
    -- Half of a command changes nothing yet, and its other half must not reach another file.
    -- Neovim 0.9 does not tell what was typed.
    vim.on_key(function(_, typed)
      if is_key(typed) then
        stop_background()
      end
    end, typed_keys)
    if telling then
      told = tell(what, function()
        stop_background()
      end)
    end
    local ok, result = pcall(start, function(...)
      if stopped then
        return
      end
      finished()
      if still_there() then
        finish(...)
      end
    end)
    if not ok and not stopped then
      stop_background()
    end
    assert(ok, result)
    stop = result
    -- It has ended within start().
    if stopped then
      stop = nil
    end
  end,
    still_there
end

local function clock_ms()
  return uv.hrtime() / 1e6
end

-- Inside a key press, wait there for a moment, so that what is typed right after the key
-- goes where the key leads. All steps of one key share that moment. What is not done then
-- goes on in the background, and the editor is free. `clicked` means the mouse, not a key.
local function in_key_press(win, bufnr, clicked)
  if vim.fn.reg_executing() ~= "" then
    return in_macro
  end
  local later, still_there = in_background(win, bufnr, true)
  local ready = require("nvim_workspace.core.ready")
  local begun, free = clock_ms(), false

  return function(start, what, finish)
    if free then
      later(start, what, finish)
      return
    end
    local waiting, answer = true, nil
    later(start, what, function(...)
      if waiting then
        answer = { ... }
      else
        finish(...)
      end
    end)
    local function wait_until(ms)
      local left = math.max(0, math.floor(begun + ms - clock_ms()))
      local _, why = vim.wait(left, function()
        return answer ~= nil
      end, 1)
      return why == -2
    end
    local stopped = wait_until(ready.key_press_ms)
    if not answer and not stopped then
      -- What is typed by now is meant for the place where this key leads, not for this file.
      -- It gets a little more time, and is used up without an answer. After a click it is
      -- mostly the button going up, which changes nothing.
      if not clicked and vim.fn.getchar(1) ~= 0 then
        stopped = wait_until(ready.quiet_ms)
      end
      stopped = stopped or not answer and ready.interrupted()
    end
    if stopped and not answer then
      stop_background()
      return
    end
    waiting = false
    if answer then
      -- Something else can have happened together with the answer.
      if still_there() then
        finish(unpack(answer))
      end
    else
      free = true
    end
  end
end

-- Neovim's own `gd`: the first place of the word in this file. Returns whether it has moved
-- the cursor. It searches, but what the user searches for stays as it was.
local function goto_in_file()
  local forward = vim.v.searchforward
  local before = vim.api.nvim_win_get_cursor(0)
  pcall(vim.cmd, "silent keeppatterns normal! gd")
  vim.v.searchforward = forward
  if vim.deep_equal(vim.api.nvim_win_get_cursor(0), before) then
    return false
  end
  pcall(vim.cmd, "normal! zv")
  return true
end

local function follow(clicked)
  local win, bufnr = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  local path_first = config().path_first_filetypes[vim.bo[bufnr].filetype] == true
  local searched, too_large, ambiguous = false, false, false
  local elsewhere
  local variable = shell_filetype(bufnr) and on_variable(bufnr)
  stop_background()
  local in_key = in_key_press(win, bufnr, clicked)

  if vim.bo[bufnr].buftype == "quickfix" then
    -- What Enter does there.
    pcall(vim.cmd, "normal! \r")
    return
  end
  if vim.fn.getcmdwintype() ~= "" then
    -- No other file can be opened from there.
    goto_in_file()
    return
  end
  local request = definition_request(win, bufnr)

  -- Runs one of the two searches: `finish(locations)`.
  local function search_shell(continue, find, finish)
    local symbol = vim.fn.expand("<cword>")
    continue(
      function(done)
        return find(symbol, bufnr, function(locations, large)
          done({ locations = locations, large = large })
        end)
      end,
      "Searching for the definition of " .. symbol,
      function(answer)
        too_large = too_large or answer.large
        finish(answer.locations)
      end
    )
  end

  -- What the rest of HOME and its libraries have, searched once: `finish(locations)`.
  local function search_libraries(continue, finish)
    search_shell(continue, function(symbol, buffer, done)
      if elsewhere then
        done(elsewhere)
        return function() end
      end
      return find_library_locations(symbol, buffer, done)
    end, function(locations)
      elsewhere = locations
      finish(locations)
    end)
  end

  -- Go to one of the locations, or call `missing`.
  local function go_to_one(locations, missing)
    local location, reason = choose_location(locations, bufnr)
    if location then
      jump_to(location)
      return
    end
    ambiguous = ambiguous or reason ~= "missing"
    missing()
  end

  -- Search for the shell function at the cursor, and call `missing` without one.
  local function shell_definition(continue, missing)
    if searched or not shell_filetype(bufnr) then
      missing()
      return
    end
    searched = true
    search_shell(continue, find_shell_locations, function(locations)
      local _, reason = choose_location(locations, bufnr)
      if reason ~= "fallbacks" then
        go_to_one(locations, missing)
        return
      end
      search_libraries(continue, function(others)
        go_to_one(vim.list_extend(vim.deepcopy(locations), others), missing)
      end)
    end)
  end

  -- The same in the rest of HOME and its libraries. Only after everything else, so that a
  -- function of the same name there never replaces what the language server knows.
  local function library_definition(continue, missing)
    if ambiguous or too_large or variable or not shell_filetype(bufnr) then
      missing()
      return
    end
    search_libraries(continue, function(locations)
      go_to_one(locations, missing)
    end)
  end

  -- Only a library that the file names. That is certain, and the language server can be
  -- busy for seconds after its start.
  local function named_definition(continue, missing)
    if ambiguous or too_large then
      missing()
      return
    end
    search_libraries(continue, function(locations)
      local named = named_location(locations, bufnr)
      if named then
        jump_to(named)
      else
        missing()
      end
    end)
  end

  -- After the message that there is no answer, this would be a second one.
  local told = false

  local function report_missing()
    if told then
      return
    end
    if ambiguous then
      notify("multiple shell definitions found for " .. vim.fn.expand("<cword>"))
    elseif too_large then
      notify(
        "No definition found in the search index, and this repository is too large to "
          .. "search without one. Try the text picker (:WorkspaceGrep).",
        vim.log.levels.INFO
      )
    elseif #definition_clients(bufnr) > 0 then
      notify("No locations found", vim.log.levels.INFO)
    elseif not goto_in_file() then
      notify(
        'method "textDocument/definition" is not supported by any server activated for this buffer'
      )
    end
  end

  -- Ask the language servers, and go where they say or call `missing`. A patient question
  -- waits also for a server that is still starting, or that does not know the project yet.
  local function ask(patient, missing)
    in_background(win, bufnr)(
      function(done)
        return server_answer.ask({
          patient = patient,
          clients = function()
            return definition_clients(bufnr)
          end,
          coming = function()
            return lsp.coming(bufnr, config().server_programs)
          end,
          request = request.send,
          found = function(results)
            return #lsp_items(results) > 0
          end,
          late = function(name)
            if ambiguous or too_large then
              report_missing()
            elseif not told then
              notify("No answer from " .. (name ~= "" and name or "the language server"))
            end
            told = true
          end,
        }, done)
      end,
      nil,
      function(results)
        if results and next(results) then
          request.jump(results)
        elseif results then
          missing()
        end
      end
    )
  end

  -- A server can still have the answer. Everything that needs no server has been tried.
  local function wait_for_server()
    local waits = lsp.coming(bufnr, config().server_programs) ~= nil
    for _, client in ipairs(definition_clients(bufnr)) do
      waits = waits or lsp.is_busy(client)
    end
    if not waits then
      report_missing()
      return
    end
    ask(true, report_missing)
  end

  local function last_step(continue)
    shell_definition(continue, function()
      library_definition(continue, wait_for_server)
    end)
  end

  local function fallback(continue)
    local before = path_first and { shell_path_at_cursor(bufnr) } or {}
    local now = path_first and { shell_path_at_cursor(bufnr, true) } or {}
    -- Already tried, unless a directive put it off.
    if path_first and before[1] == now[1] and before[2] == now[2] then
      last_step(continue)
      return
    end
    go_to_file(continue, bufnr, function()
      last_step(continue)
    end, true)
  end

  local function ask_server()
    if #definition_clients(bufnr) == 0 then
      fallback(in_key)
      return
    end
    ask(false, function()
      fallback((in_background(win, bufnr, true)))
    end)
  end

  -- Configured HOME shell paths use a bounded local index that is often faster
  -- and more complete than waiting for bashls on helper functions.
  local function definition()
    if variable or not prefer_shell_definition(bufnr) then
      ask_server()
      return
    end
    -- The file itself comes before all others.
    local own = lines_defining(vim.fn.expand("<cword>"), bufnr)
    if #own == 1 then
      jump_to({ path = vim.api.nvim_buf_get_name(bufnr), line = own[1], col = 1 })
      return
    end
    if #own > 1 then
      ask_server()
      return
    end
    shell_definition(in_key, function()
      named_definition(in_key, ask_server)
    end)
  end

  -- Shell-like files often contain quoted real paths while shell LSP coverage is
  -- uneven. Other source buffers should let LSP own ambiguous tokens first,
  -- because language servers understand generated files and include paths.
  if path_first then
    go_to_file(in_key, bufnr, definition)
  elseif shell_filetype(bufnr) then
    look(in_key, files_to_look_at(bufnr), nil, definition)
  else
    ask_server()
  end
end

-- `goto` is a Lua keyword in newer parsers. Keep the public key stable while
-- using bracket syntax so the module works across Neovim/Lua builds.
M["goto"] = function()
  follow(false)
end

-- Prefer this alias in host configs. It avoids Lua keyword syntax friction while
-- preserving the original `goto` key for callers that already use bracket form.
M.follow = M["goto"]

-- `follow()` ends with the first place in the file, as Neovim's own `gd`. A config that is
-- newer than this module can ask before it gives `gd` to it.
M.finds_in_file = true

local function move_to_mouse(pos)
  pos = pos or vim.fn.getmousepos()
  local winid = tonumber(pos.winid) or 0
  local line = tonumber(pos.line) or 0
  local column = tonumber(pos.column) or 0

  if winid == 0 or line <= 0 or column <= 0 then
    return false
  end

  local win = winid
  if not vim.api.nvim_win_is_valid(win) then
    local winnr = vim.fn.win_id2win(winid)
    if winnr == 0 then
      return false
    end
    win = vim.api.nvim_tabpage_list_wins(0)[winnr]
    if not win or not vim.api.nvim_win_is_valid(win) then
      return false
    end
  end

  local bufnr = vim.api.nvim_win_get_buf(win)
  if line > vim.api.nvim_buf_line_count(bufnr) then
    return false
  end

  -- Mouse APIs report a Vim window ID. API calls use window handles. Prefer the
  -- Vim ID for focus because it follows Neovim's own mouse-position contract,
  -- then fall back to the normalized API handle for synthetic test positions.
  if vim.fn.win_gotoid(winid) ~= 1 then
    local ok = pcall(vim.api.nvim_set_current_win, win)
    if not ok then
      return false
    end
  end

  local text = vim.api.nvim_buf_get_lines(bufnr, line - 1, line, false)[1] or ""
  local col = math.min(math.max(column - 1, 0), #text)
  local ok = pcall(vim.api.nvim_win_set_cursor, win, { line, col })
  return ok
end

function M.goto_mouse(pos)
  -- Lua mouse mappings do not run the built-in cursor placement first. Move to
  -- the clicked buffer position explicitly so Ctrl-click follows what was
  -- clicked, not whatever happened to be under the previous cursor.
  if not move_to_mouse(pos) then
    return false
  end

  follow(true)
  return true
end

return M
