-- Shared workspace/path helpers for Neovim integrations.
--
-- This module owns root detection and path normalization across custom nvim
-- features. Tool-specific modules should build on this instead of rediscovering
-- repos or reimplementing HOME symlink handling.
--
-- Internal module: host configs should use the top-level nvim_workspace facade.
-- Only functions re-exported from that facade are part of the public API.

local M = {}
local uv = require("nvim_workspace.core.uv")
local vcs_markers = { ".git", ".hg", ".jj", ".svn" }

local function strip_trailing_slash(path)
  if path == "/" then
    return path
  end
  return (path:gsub("/+$", ""))
end

local home = strip_trailing_slash(vim.fn.fnamemodify(vim.env.HOME or "~", ":p"))
local home_aliases
-- When to look at the links in HOME again, because one of them had not answered.
local home_aliases_expire
M.vcs_markers = vcs_markers

-- Expand user/env syntax and produce an absolute path without resolving
-- symlinks. Use canonical() when realpath comparison is needed instead.
--
-- Never with vim.fn.expand(): most paths come from the disk, and a name is no pattern.
function M.absolute_path(path)
  local function value(name)
    return vim.env[name]
  end
  path = path:gsub("%${([%a_][%w_]*)}", value):gsub("%$([%a_][%w_]*)", value)
  return strip_trailing_slash(vim.fn.fnamemodify(path, ":p"))
end

-- `path` as a pattern for vim.fn.glob() that means only itself, to stand in front of the
-- real pattern. Only what has a meaning there: a backslash gives others, such as
-- parentheses, one that they do not have without it.
function M.literal_pattern(path)
  return (path:gsub("([%[%]{}`$'\"\\ %c*?])", "\\%1"))
end

local function path_contains(root, path)
  return path == root
    or root == "/" and path:sub(1, 1) == "/"
    or path:sub(1, #root + 1) == root .. "/"
end

-- Include the separator so aliases can be joined without special-casing the
-- filesystem root at every consumer.
local function path_suffix(root, path)
  if path == root then
    return ""
  end
  return root == "/" and path or path:sub(#root + 1)
end

local function current_file_name()
  if vim.bo.filetype == "neo-tree" or vim.bo.buftype ~= "" then
    return nil
  end

  local name = vim.api.nvim_buf_get_name(0)
  if name == "" or name:match("^%w[%w+.-]*://") then
    return nil
  end
  return name
end

-- Cache top-level HOME symlinks so integrations can prefer the path the user
-- opened, such as ~/repo, over less readable canonical mount paths.
local function load_home_aliases()
  if home_aliases then
    return home_aliases
  end

  local entries = {}
  local scan = uv.fs_scandir(home)
  while scan do
    local name = uv.fs_scandir_next(scan)
    if not name then
      break
    end
    entries[#entries + 1] = { name = name, real = uv.fs_realpath(home .. "/" .. name) }
  end
  M.set_home_aliases(entries)
  return home_aliases
end

-- Set the aliases from the entries of HOME, each with where it leads. A caller that
-- finds out by itself keeps the scan above from happening. The order of the entries
-- decides between two links to the same place. `complete` is false if some of them had
-- not answered.
function M.set_home_aliases(entries, complete)
  home_aliases_expire = complete == false and uv.now() + 60 * 1000 or nil
  home_aliases = {}
  for _, entry in ipairs(entries) do
    local visible = home .. "/" .. entry.name
    local real = entry.real and strip_trailing_slash(entry.real)
    -- Prefer user-facing symlinks such as ~/repo over canonical mount paths,
    -- but only when the HOME entry actually resolves somewhere else.
    if real and real ~= visible then
      home_aliases[#home_aliases + 1] = { visible = visible, canonical = real }
    end
  end

  table.sort(home_aliases, function(a, b)
    return #a.canonical > #b.canonical
  end)
end

--- Whether somebody who can look at the links in HOME in the background should do so.
function M.home_links_wanted()
  return not home_aliases or home_aliases_expire ~= nil and uv.now() > home_aliases_expire
end

-- A new file has no realpath, but its existing parent can still be a symlink.
-- Keep the filename intact so named new buffers share existing-file scope.
local function real_path(path)
  local canonical = uv.fs_realpath(path)
  if not canonical and not uv.fs_stat(path) then
    local parent = uv.fs_realpath(vim.fs.dirname(path))
    canonical = parent and (parent .. "/" .. vim.fs.basename(path))
  end
  return strip_trailing_slash(canonical or path)
end

-- Map canonical paths back through visible HOME aliases when possible. This
-- keeps picker and Neo-tree paths on the same user-facing root. Terminal click
-- handling intentionally lives outside workspace root policy.
local function home_visible_path(path)
  local normalized = M.absolute_path(path)
  if path_contains(home, normalized) then
    return normalized
  end

  local canonical = real_path(normalized)
  for _, alias in ipairs(load_home_aliases()) do
    if path_contains(alias.canonical, canonical) then
      return alias.visible .. path_suffix(alias.canonical, canonical)
    end
  end
  return normalized
end

-- The broadest intentional workspace root. Picker commands use this for
-- explicit "search everything under HOME" actions.
function M.default_root()
  return home
end

-- Convert a path-like input to the directory integrations should operate on.
-- Existing files become their parent directories; directories stay directories.
function M.normalize(path)
  if not path or path == "" then
    return home
  end

  local absolute = M.absolute_path(path)
  local stat = uv.fs_stat(absolute)
  if stat and stat.type ~= "directory" then
    return vim.fs.dirname(absolute)
  end
  return absolute
end

-- Resolve a normalized directory to its real filesystem location when possible.
-- This is for equality/prefix comparisons, not display.
function M.canonical(path)
  local normalized = M.normalize(path)
  -- Compare real paths when possible so symlinked roots match repo roots
  -- returned by host detectors, while preserving normalized paths for missing
  -- dirs.
  return strip_trailing_slash(uv.fs_realpath(normalized) or normalized)
end

-- Return the active file's directory while preserving visible HOME aliases.
-- Missing files are handled as new buffers rooted at their existing parent.
local function file_dir(name)
  local visible = home_visible_path(name)
  local stat = uv.fs_stat(M.absolute_path(visible))
  if stat and stat.type == "directory" then
    return M.normalize(visible)
  end
  if stat then
    return M.normalize(vim.fs.dirname(visible))
  end

  -- New, not-yet-written buffers have no filesystem metadata. Resolve the
  -- parent separately so symlinked HOME aliases still win when the directory
  -- exists but the file does not.
  return M.normalize(home_visible_path(vim.fs.dirname(name)))
end

-- Directory of the current real file buffer. Special buffers deliberately
-- return nil so commands do not accidentally operate from nvim's cwd.
function M.current_file_dir()
  local name = current_file_name()
  if name then
    return file_dir(name)
  end
  -- Callers that run external tools should use this instead of
  -- current_buffer_dir() when falling back to process cwd would be surprising.
  return nil
end

-- Best-effort current workspace directory. Falls back to nvim's cwd for UI
-- contexts such as pickers where a non-file buffer still needs a default.
function M.current_buffer_dir()
  return M.later_buffer_dir()()
end

-- Return a function for the current_buffer_dir() of this moment, and the paths that it
-- looks at. They can be on a slow mount, so ask only when somebody needs the answer.
function M.later_buffer_dir()
  local name, cwd = current_file_name(), uv.cwd()
  return function()
    return name and file_dir(name) or M.normalize(home_visible_path(cwd or home))
  end, { name or cwd }
end

-- True when path is under root, accepting either visible or canonical forms.
function M.contains(root, path)
  local normalized_root = M.normalize(root)
  local normalized_path = M.normalize(path)
  if path_contains(normalized_root, normalized_path) then
    return true
  end

  local canonical_root = M.canonical(root)
  local canonical_path = M.canonical(path)
  return path_contains(canonical_root, canonical_path)
end

-- Return path rewritten under root's visible spelling, or nil if it is outside
-- root. Use this before showing filesystem results from canonical backends.
function M.visible_path(root, path)
  local normalized_root = M.normalize(root)
  local normalized_path = home_visible_path(path)
  if path_contains(normalized_root, normalized_path) then
    return normalized_path
  end

  local canonical_root = M.canonical(root)
  local canonical_path = real_path(M.absolute_path(path))
  if path_contains(canonical_root, canonical_path) then
    return normalized_root == "/" and canonical_path
      or normalized_root .. path_suffix(canonical_root, canonical_path)
  end
  return nil
end

-- Return a canonical path relative to root, or nil when the path is outside
-- root. Callers use this for repo-relative labels and filtering.
function M.relative_path(root, path)
  local canonical_root = M.canonical(root)
  local normalized_path = M.absolute_path(path)
  local canonical_path = strip_trailing_slash(uv.fs_realpath(normalized_path) or normalized_path)
  if canonical_path == canonical_root then
    return ""
  end
  if not path_contains(canonical_root, canonical_path) then
    return nil
  end
  return path_suffix(canonical_root, canonical_path):sub(2)
end

-- Return a root-relative path while preserving the visible path spelling.
-- Git worktrees need this for tracked symlinks: the index stores the link path
-- under the work tree, not the realpath of the link target.
function M.visible_relative_path(root, path)
  local normalized_root = M.normalize(root)
  local visible = M.visible_path(normalized_root, path)
  if not visible then
    return nil
  end
  if visible == normalized_root then
    return ""
  end
  return path_suffix(normalized_root, visible):sub(2)
end

-- Compact a root for prompts, titles, and notifications.
function M.display(root)
  local normalized = M.normalize(root)
  if normalized == home then
    return "~"
  end
  if normalized:sub(1, #home + 1) == home .. "/" then
    return "~" .. normalized:sub(#home + 1)
  end
  return normalized
end

-- `path` as a pattern in which only `*` and `?` keep their meaning.
local function wildcard_pattern(path)
  return (M.literal_pattern(path):gsub("\\([*?])", "%1"))
end

-- The folder that the user typed. It can begin with a name for a file, such as `%:h`, have
-- a backslash before a space, and `*` and `?` for the rest of a name.
local function typed_dir(input)
  local buffer, rest = input:match("^([%%#]%d*[:phtre.~]*)(.*)$")
  if buffer and (rest == "" or rest:sub(1, 1) == "/") and not uv.fs_stat(input) then
    local name = vim.fn.expand(buffer)
    input = name ~= "" and name .. rest or input
  end
  local dir = M.normalize(input)
  if uv.fs_stat(dir) then
    return dir
  end
  local unescaped = M.normalize((input:gsub("\\(.)", "%1")))
  if uv.fs_stat(unescaped) then
    return unescaped
  end
  if input:find("[*?]") then
    local ok, matches = pcall(vim.fn.glob, wildcard_pattern(dir), true, true)
    if ok and #matches == 1 then
      return M.normalize(matches[1])
    end
  end
  return dir
end

--- Complete the folder that is typed into prompt_for_dir(). Neovim's own completion of
--- folders takes the names for patterns.
function M.complete_dir(lead)
  if lead == "~" then
    return { "~/" }
  end
  local typed, name = lead:match("^(.*/)([^/]*)$")
  typed, name = typed or "", name or lead
  local parent = M.absolute_path(typed == "" and "." or typed)
  local pattern = M.literal_pattern(parent == "/" and "" or parent) .. "/"
  local found = {}
  local ok, dirs = pcall(vim.fn.glob, pattern .. wildcard_pattern(name) .. "*/", false, true)
  for _, dir in ipairs(ok and dirs or {}) do
    found[#found + 1] = typed .. vim.fs.basename((dir:gsub("/+$", ""))) .. "/"
  end
  return found
end

-- Shared directory prompt for UI surfaces that let the user re-scope a tool.
-- Keep the normalize/schedule behavior here so pickers, Neo-tree, and future
-- root-aware widgets do not each rediscover the same input teardown details.
function M.prompt_for_dir(default_root, callback, opts)
  opts = opts or {}
  vim.ui.input({
    prompt = opts.prompt or "Directory: ",
    default = M.display(default_root or M.current_buffer_dir()),
    completion = "customlist,v:lua.require'nvim_workspace.core.workspace'.complete_dir",
  }, function(input)
    if not input or input == "" then
      return
    end
    vim.schedule(function()
      callback(typed_dir(input))
    end)
  end)
end

-- Delegate large-repo decisions to host/work overlays while centralizing the
-- defensive wrapper. Most callers should use canonical paths so symlinks share
-- policy; pass { canonical = false } only when the caller has an explicit root
-- whose spelling must be preserved, such as an already-open Neo-tree root.
function M.is_large_repo(root, opts)
  if type(root) ~= "string" or root == "" then
    return false
  end

  local config = require("nvim_workspace.config").get()
  local detector = config.large_root_detector or rawget(_G, "in_large_repo")
  if type(detector) ~= "function" then
    return false
  end

  local detector_opts = opts or {}
  local detector_root = detector_opts.canonical == false and root or M.canonical(root)
  local forwarded_opts = vim.deepcopy(detector_opts)
  forwarded_opts.canonical = nil
  if next(forwarded_opts) == nil then
    forwarded_opts = nil
  end

  -- Work overlays own the actual classifier. Keep the call boundary here so
  -- integrations share nil/error handling without learning this private option.
  local ok, result = pcall(detector, detector_root, forwarded_opts)
  return ok and result == true
end

local function configured_workspace()
  return require("nvim_workspace.config").get().workspace or {}
end

-- Work that `in_background()` runs, by coroutine.
local background = setmetatable({}, { __mode = "k" })
-- What each detector last said about a directory. Only for when there is no time to ask.
local last_answers = {}
local detector_limit_ms = 2000

-- Pause this coroutine until the detector has called back, or time is up.
local function await_detector(work, detector, start, opts)
  local key = (opts.kind or "") .. "\0" .. start
  local paused, answered, answer = false, false, nil
  local function reply(root)
    if answered then
      return
    end
    answered, answer = true, root
    if paused then
      work.go()
    end
  end
  local called = false
  opts.callback = function(root)
    -- Only the first answer counts. One that is too late is still good for the next time.
    if called then
      return
    end
    called = true
    vim.schedule(function()
      last_answers[key] = type(root) == "string" and root or false
      reply(root)
    end)
  end

  local ok, root = pcall(detector, start, opts)
  if not ok or root ~= true then
    return ok, root
  end
  work.give_up = function()
    if not answered then
      work.unknown = work.unknown or last_answers[key] == nil
      reply(last_answers[key])
    end
  end
  if work.hurried then
    work.give_up()
  else
    vim.defer_fn(work.give_up, detector_limit_ms)
    paused = true
    coroutine.yield()
  end
  work.give_up = nil
  return true, answer
end

--- Run `work()`, and `finish(result)` after it. While a detector of the host takes its
--- time, the editor goes on. A detector can do that if it finds `opts.callback`: it
--- returns true and calls that later. Returns `stop()`, after which nothing runs any
--- more, and `hurry()`, which takes the last known answers instead of waiting.
function M.in_background(work, finish)
  local state = {}
  local thread = coroutine.create(work)
  background[thread] = state
  function state.go()
    if state.stopped then
      return
    end
    local ok, result = coroutine.resume(thread)
    assert(ok, result)
    if coroutine.status(thread) == "dead" then
      finish(result)
    end
  end
  state.go()
  return function()
    state.stopped = true
  end, function()
    state.hurried = true
    if state.give_up then
      state.give_up()
    end
  end
end

--- Whether the last root found in `in_background()` is missing only because a detector
--- took too long, and had not said anything about that directory before.
function M.root_unknown()
  local work = background[coroutine.running()]
  local unknown = work ~= nil and work.unknown == true
  if work then
    work.unknown = nil
  end
  return unknown
end

local function call_detector(detector, start, opts)
  if type(detector) ~= "function" then
    return nil
  end

  -- Host detectors are optional acceleration/customization hooks. A bad return
  -- value or transient error should not make editor navigation fail; callers can
  -- still fall back to marker roots or the local directory.
  local thread = coroutine.running()
  local work = thread and background[thread]
  local ok, root
  if work then
    ok, root = await_detector(work, detector, start, opts or {})
  else
    ok, root = pcall(detector, start, opts or {})
  end
  if not ok or type(root) ~= "string" or root == "" then
    return nil
  end
  return home_visible_path(root)
end

local function marker_repo_root(start)
  local markers = vim.fs.find(vcs_markers, { path = start, upward = true, limit = 1 })
  local marker = markers[1]
  if not marker then
    return nil
  end
  return M.normalize(vim.fs.dirname(marker))
end

local function marker_root_ignored(root, config)
  if not root then
    return false
  end

  for _, ignored in ipairs(config.ignored_marker_roots or {}) do
    if
      type(ignored) == "string"
      and ignored ~= ""
      and M.contains(ignored, root)
      and M.contains(root, ignored)
    then
      return true
    end
  end
  return false
end

function M.find_home_repo_root()
  local root = call_detector(configured_workspace().home_workspace_detector, home, {
    kind = "home",
  })
  if root == home then
    return root
  end
  return nil
end

-- Detect a normal VCS workspace. Cheap marker roots win by default so opening
-- ordinary repositories does not block on host-specific probes. Hosts that need
-- to override marker roots can set workspace.prefer_marker_roots=false; marker
-- roots are still passed as context and remain the failure fallback.
function M.find_vcs_root(start)
  local cwd = M.normalize(start or M.current_buffer_dir())
  local marker_root = marker_repo_root(cwd)
  local config = configured_workspace()

  if marker_root_ignored(marker_root, config) then
    marker_root = nil
  end

  if config.prefer_marker_roots ~= false and marker_root then
    return marker_root
  end

  return call_detector(config.repo_root_detector, cwd, {
    kind = "vcs",
    marker_root = marker_root,
  }) or marker_root
end

-- Detect the full user workspace root, including any host-configured
-- HOME-shaped workspace when no normal VCS root owns the path.
function M.find_repo_root(start)
  local cwd = M.normalize(start or M.current_buffer_dir())
  return M.find_vcs_root(cwd)
    or call_detector(configured_workspace().home_workspace_detector, cwd, {
      kind = "home",
    })
end

-- Return a usable workspace root. If repo detection fails, use the normalized
-- starting directory so commands stay scoped to the current local context.
function M.repo_root(start)
  local cwd = M.normalize(start or M.current_buffer_dir())
  return M.find_repo_root(cwd) or cwd
end

return M
