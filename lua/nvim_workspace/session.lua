local M = {}
local uv = require("nvim_workspace.core.uv")

local vcs_markers = { ".git", ".hg", ".jj", ".svn" }
local group_name = "nvim_workspace_session"
local started_with_stdin = false
local save_timer = nil
-- Stops the save that is waiting for answers.
local stop_saving = nil
-- How long a save waits for files that do not answer. Quitting waits only that long after
-- the last answer, and a bit longer for the first one, when the machine is busy.
local save_limit_ms = 2000
local exit_limit_ms = 250
local exit_first_ms = 1000
local setup_generation = 0

local function enabled()
  return not started_with_stdin and not vim.g.disable_session_restore
end

local function plugin()
  if not enabled() then
    return nil
  end

  local ok, persistence_plugin = pcall(require, "persistence")
  if not ok then
    return nil
  end
  return persistence_plugin
end

-- Sessions can keep buffers for files that have since been deleted. Prune those
-- before the rest of startup code sees them so pickers, bufferline, and filetype
-- refreshes do not resurrect dead paths from an old mksession file.
-- With `answered`, only the files in it are looked at.
function M.delete_missing_buffers(answered)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if
      vim.bo[buf].buftype == ""
      and name ~= ""
      and not name:match("^%w[%w+.-]*://")
      -- Nobody could type before the look without `answered`.
      and (not answered or answered[name] and not vim.bo[buf].modified)
      and not uv.fs_stat(name)
    then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end
end

-- The files of the open buffers.
local function open_files()
  local names = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) or ""
    if name ~= "" and not name:match("^%w[%w+.-]*://") then
      names[#names + 1] = name
    end
  end
  return names
end

-- Session sourcing restores the file window, cursor, folds, and topline before
-- LazyVim has finished its lazy filetype setup. Re-run detection without
-- re-reading the file: `:edit` would fire BufReadPost again, and LazyVim's
-- last-location autocmd would prefer the ShaDa '"' mark over the session cursor.
function M.refresh_current_filetype()
  local name = vim.api.nvim_buf_get_name(0)
  if name == "" then
    return
  end

  local win = vim.api.nvim_get_current_win()
  local view = vim.fn.winsaveview()
  local ok = pcall(vim.cmd, "filetype detect")
  if not ok and vim.filetype and type(vim.filetype.match) == "function" then
    -- Minimal/headless configs may not have created the filetypedetect group.
    -- Match directly instead of re-reading the file or depending on startup
    -- autocmds.
    local ft = vim.filetype.match({ buf = 0, filename = name })
    if type(ft) == "string" and ft ~= "" then
      vim.bo.filetype = ft
    end
  end
  if vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_call(win, function()
      vim.fn.winrestview(view)
    end)
  end
end

local function path_contains(root, path)
  return path == root or path:sub(1, #root + 1) == root .. "/"
end

local function has_nested_vcs_marker(dir, root)
  if not path_contains(root, dir) or dir == root then
    return false
  end

  local found = vim.fs.find(vcs_markers, { path = dir, upward = true, stop = root, limit = 1 })
  return #found > 0
end

local function workspace()
  return require("nvim_workspace.core.workspace")
end

-- Persistence names sessions by Neovim's launch cwd. Save aliases for file
-- roots too so launching from HOME, a project, or an explorer-focused exit all
-- restore the same current work. With `answered`, only the files in it are looked at.
local function file_session_roots(answered)
  local ws = workspace()
  local cwd = ws.normalize(vim.fn.getcwd())
  local default_root = ws.default_root()
  local roots = {}
  local seen = {}
  local known_roots = { cwd }
  local known_seen = { [cwd] = true }

  local function add_known(root)
    if type(root) == "string" and root ~= "" and not known_seen[root] then
      known_seen[root] = true
      table.insert(known_roots, 1, root)
    end
  end

  local function add(root)
    if root ~= cwd and not seen[root] then
      seen[root] = true
      roots[#roots + 1] = root
    end
    add_known(root)
  end

  local function covered_root(dir)
    for _, root in ipairs(known_roots) do
      if path_contains(root, dir) and not has_nested_vcs_marker(dir, root) then
        return root
      end
    end
    return nil
  end

  for _, name in ipairs(open_files()) do
    local known = not answered or answered[name]
    if known then
      local dir = ws.normalize(vim.fs.dirname(name))
      local root = covered_root(dir) or ws.find_repo_root(dir)
      if answered and ws.root_unknown() and not root then
        -- A session of its own could take the place of the right one.
        known = false
      elseif root then
        add(root)
      elseif cwd == default_root or not ws.contains(cwd, dir) then
        -- A project-launched editor saving src/file.lua should not mint a
        -- stale-prone src/ session, but a HOME-launched editor still benefits
        -- from a narrower alias for standalone work outside a VCS root.
        add(dir)
      end
    end

    -- Keep the broad HOME session fresh for files under HOME, otherwise a
    -- later plain `nvim` from HOME can restore an older session.
    if path_contains(default_root, name) or known and ws.contains(default_root, name) then
      add(default_root)
    end
  end

  return roots
end

-- The plugin names and writes a session by the current directory, so go to each root.
-- Nobody else needs to hear of that: the directory is the same afterwards.
local function save_in(roots, persistence_plugin)
  if #roots == 0 then
    return
  end

  local function go(command, dir)
    vim.cmd({
      cmd = command,
      args = { dir },
      magic = { file = false, bar = false },
      mods = { noautocmd = true },
    })
  end
  -- `:cd` ends a directory that only this window or tab has.
  local cwd, global = vim.fn.getcwd(), vim.fn.getcwd(-1, -1)
  local own = vim.fn.haslocaldir() == 1 and "lcd" or vim.fn.haslocaldir(-1) == 1 and "tcd"
  local ok, err = pcall(function()
    for _, root in ipairs(roots) do
      go("cd", root)
      persistence_plugin.save()
    end
  end)
  go("cd", global)
  if own then
    go(own, cwd)
  end
  if not ok then
    assert(ok, err)
  end
end

function M.save_alias_sessions(persistence_plugin)
  save_in(file_session_roots(), persistence_plugin)
end

function M.load()
  if vim.fn.argc() ~= 0 then
    return
  end

  local persistence_plugin = plugin()
  if persistence_plugin then
    M.load_current(persistence_plugin)
  end
end

function M.load_current(persistence_plugin)
  persistence_plugin.load()
  -- Nvim always persists the arglist in :mksession regardless of
  -- sessionoptions; clear it so closed files do not reappear.
  vim.cmd("%argdelete")

  vim.schedule(function()
    M.refresh_current_filetype()
    -- There can be many, also on a mount that sleeps, and nobody waits for them.
    require("nvim_workspace.core.ready").ask(open_files(), function(answered)
      local current = vim.api.nvim_get_current_buf()
      M.delete_missing_buffers(answered)
      if vim.api.nvim_get_current_buf() ~= current then
        M.refresh_current_filetype()
      end
    end, save_limit_ms)
  end)
end

function M.save()
  local persistence_plugin = plugin()
  if persistence_plugin then
    M.save_current(persistence_plugin)
  end
end

function M.save_current(persistence_plugin)
  persistence_plugin.save()
  M.save_alias_sessions(persistence_plugin)
end

-- The files and folders that saving looks at. The first two it also goes to.
local function files_to_save()
  local paths = { vim.fn.getcwd(), vim.fn.getcwd(-1, -1), workspace().default_root() }
  return vim.list_extend(paths, open_files()), paths[1], paths[2]
end

local function stop_save()
  if stop_saving then
    stop_saving()
    stop_saving = nil
  end
end

local message_filetypes = {
  gitcommit = true,
  gitrebase = true,
  hgcommit = true,
  jj = true,
  jjdescription = true,
}

-- Whether version control opened the editor for a message, and nothing else is open.
-- That is no work to come back to, and must not take the place of the session.
local function only_message()
  local found = false
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) ~= "" then
      if not message_filetypes[vim.bo[buf].filetype] then
        return false
      end
      found = true
    end
  end
  return found
end

-- Run `callback` once no autocommand runs, and return a function that stops waiting, or
-- nil when it ran at once. One that waits lets others run in the middle of its work, as
-- a formatter does during `:write`. Saving changes the working directory for a moment,
-- and Neovim 0.12 then fails to write the file (E212). Before 0.10 it does not tell.
local function after_autocommands(callback)
  local function is_free()
    return vim.fn.exists("*state") == 0 or vim.fn.state("x") == ""
  end
  if is_free() then
    callback()
    return nil
  end
  local timer = assert(uv.new_timer())
  local function stop()
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end
  timer:start(
    50,
    50,
    vim.schedule_wrap(function()
      if not timer:is_closing() and is_free() then
        stop()
        callback()
      end
    end)
  )
  return stop
end

-- Save like M.save(), but let the editor go on while files and programs take their time.
-- What does not answer has no session of its own.
local function save_later()
  local persistence_plugin = plugin()
  if not persistence_plugin or only_message() then
    return
  end

  stop_save()
  local paths, cwd, global = files_to_save()
  local function save_aliases(roots)
    stop_saving = nil
    if vim.fn.getcwd() == cwd and vim.fn.getcwd(-1, -1) == global then
      save_in(roots, persistence_plugin)
    end
  end
  local function save(answered)
    stop_saving = nil
    if vim.fn.getcwd() ~= cwd or vim.fn.getcwd(-1, -1) ~= global then
      save_later()
      return
    end
    -- `:mksession` goes to the current directory.
    if not answered[cwd] then
      return
    end
    persistence_plugin.save()
    if not answered[global] then
      return
    end
    local finished = false
    local stop = workspace().in_background(function()
      return file_session_roots(answered)
    end, function(roots)
      finished = true
      stop_saving = after_autocommands(function()
        save_aliases(roots)
      end)
    end)
    if not finished then
      stop_saving = stop
    end
  end
  stop_saving = require("nvim_workspace.core.ready").ask(paths, function(answered)
    local stop = after_autocommands(function()
      save(answered)
    end)
    -- Without one, `save` has set its own.
    stop_saving = stop or stop_saving
  end, save_limit_ms)
end

-- Save like M.save(), but a file or a program that does not answer must not keep the
-- editor open.
local function save_at_exit()
  local persistence_plugin = plugin()
  stop_save()
  if not persistence_plugin or only_message() then
    return
  end

  local paths, cwd, global = files_to_save()
  local done = false
  local stop, answered = require("nvim_workspace.core.ready").ask(paths, function()
    done = true
  end, save_limit_ms)
  vim.wait(exit_first_ms, function()
    return done or next(answered) ~= nil
  end, 1)
  local count
  repeat
    count = vim.tbl_count(answered)
    vim.wait(exit_limit_ms, function()
      return done
    end, 1)
  until done or vim.tbl_count(answered) == count
  stop()
  if not answered[cwd] then
    return
  end
  persistence_plugin.save()
  if not answered[global] then
    return
  end

  local roots
  local stop_roots, hurry = workspace().in_background(function()
    return file_session_roots(answered)
  end, function(found)
    roots = found
  end)
  if not roots then
    vim.wait(exit_limit_ms, function()
      return roots ~= nil
    end, 1)
    hurry()
  end
  stop_roots()
  save_in(roots or {}, persistence_plugin)
end

function M.setup(opts)
  local config = opts or {}
  local save_debounce_ms = config.save_debounce_ms or 500
  if type(save_debounce_ms) ~= "number" or save_debounce_ms < 0 then
    save_debounce_ms = 500
  end
  started_with_stdin = false
  setup_generation = setup_generation + 1
  local generation = setup_generation

  local group = vim.api.nvim_create_augroup(group_name, { clear = true })

  if save_timer and not save_timer:is_closing() then
    save_timer:stop()
    save_timer:close()
  end
  save_timer = assert(uv.new_timer())

  vim.api.nvim_create_autocmd("StdinReadPre", {
    group = group,
    callback = function()
      started_with_stdin = true
    end,
  })

  vim.api.nvim_create_autocmd("VimEnter", {
    group = group,
    nested = true,
    callback = function()
      M.load()
    end,
  })

  vim.api.nvim_create_autocmd({ "BufAdd", "BufDelete" }, {
    group = group,
    callback = function()
      if not save_timer or save_timer:is_closing() then
        return
      end
      save_timer:stop()
      save_timer:start(
        save_debounce_ms,
        0,
        vim.schedule_wrap(function()
          if generation ~= setup_generation then
            return
          end
          save_later()
        end)
      )
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      if save_timer and not save_timer:is_closing() then
        save_timer:stop()
        save_timer:close()
      end
      save_at_exit()
    end,
  })
end

return M
