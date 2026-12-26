local M = {}
local uv = require("nvim_workspace.core.uv")
local reveal_scheduled = false
local last_files = {}
-- By tab, the names of files entered since `last_files` was set, newest last. Nobody has
-- looked at them yet: each window switch would wait for a file on a slow mount.
local entered = {}
local max_entered = 20
-- After that the tree stays where it is, until the next switch.
local reveal_limit_ms = 5000

local function workspace()
  return require("nvim_workspace.core.workspace")
end

local function current_name()
  if vim.bo.filetype == "neo-tree" or vim.bo.buftype ~= "" then
    return nil
  end

  local path = vim.api.nvim_buf_get_name(0)
  if path == "" or path:match("^%w[%w+.-]*://") then
    return nil
  end
  return path
end

local function has_scope(path)
  local stat = uv.fs_stat(path)
  if stat then
    return stat.type ~= "directory"
  end
  -- Named new buffers still have useful scope, but cannot be revealed yet.
  local parent = uv.fs_stat(vim.fs.dirname(path))
  return parent ~= nil and parent.type == "directory"
end

local function current_file()
  local path = current_name()
  return path and has_scope(path) and path or nil
end

-- The functions below take `answered`, the files that may be looked at. Without it that
-- is any file, and the caller waits for them.
local function may_look(path, answered)
  return not answered or answered[path] == true
end

local function current_filesystem_root()
  local ok, manager = pcall(require, "neo-tree.sources.manager")
  if not ok then
    return nil
  end

  local state_ok, state = pcall(manager.get_state, "filesystem")
  if state_ok and type(state) == "table" and type(state.path) == "string" and state.path ~= "" then
    return state.path
  end

  return nil
end

local function in_large_root(root)
  -- Plugin setup has no selected tree root yet. Avoid falling back to cwd or
  -- current-buffer state here; explicit roots should be the only large-repo
  -- signal Neo-tree uses.
  return workspace().is_large_repo(root, { canonical = false })
end

local function is_home_browser_root(root)
  if type(root) ~= "string" or root == "" then
    return false
  end

  local ws = workspace()
  local default_root = ws.default_root()
  if not ws.contains(default_root, root) then
    return false
  end

  -- Normal repos under HOME should keep project-style Git status. Only broad
  -- HOME/browser roots get quiet explorer behavior.
  return ws.find_vcs_root(root) == nil
end

function M.filesystem_policy(root)
  local large = in_large_root(root)
  local home_browser_root = is_home_browser_root(root)
  -- Broad HOME views use ignore files without blocking first render on a
  -- repo-wide Git ignored-path query.
  local git_aware = not large and not home_browser_root
  local hide_ignored = home_browser_root or not large
  local ws = workspace()
  local is_default_root = type(root) == "string"
    and root ~= ""
    and ws.normalize(root) == ws.default_root()
  local ignore_files = hide_ignored and { ".neotreeignore", ".ignore" } or {}
  if home_browser_root and is_default_root then
    -- ~/.ignore is usually tuned for fd/ripgrep and may hide entire repos by
    -- name. Neo-tree expands interactively, so broad HOME views use the
    -- tree-specific ignore file instead.
    ignore_files = { ".neotreeignore" }
  end

  return {
    enable_git_status = git_aware,
    filtered_items = {
      hide_dotfiles = true,
      hide_gitignored = git_aware,
      hide_ignored = hide_ignored,
      ignore_files = ignore_files,
    },
  }
end

function M.apply_filesystem_policy(policy)
  if type(policy) ~= "table" then
    return
  end

  local ok, neotree = pcall(require, "neo-tree")
  if ok and type(neotree.config) == "table" then
    -- Neo-tree still consults this global during navigation even when the
    -- filesystem state carries per-root filter overrides.
    neotree.config.enable_git_status = policy.enable_git_status
  end
end

local function apply_filesystem_state_policy(state, root)
  if type(state) ~= "table" or state.name ~= "filesystem" then
    return
  end
  if type(root) ~= "string" or root == "" then
    return
  end

  local policy = M.filesystem_policy(root)
  M.apply_filesystem_policy(policy)
  state.enable_git_status = policy.enable_git_status
  state.filtered_items =
    vim.tbl_deep_extend("force", state.filtered_items or {}, policy.filtered_items or {})
end

local function visible_file(root, path)
  if type(root) ~= "string" or root == "" or type(path) ~= "string" or path == "" then
    return nil
  end

  local ok, visible = pcall(function()
    return workspace().visible_path(root, path)
  end)
  return ok and visible or nil
end

---Choose a useful root without narrowing an existing containing tree.
local function root_for_file(path, root)
  if visible_file(root, path) then
    return root
  end

  local ws = workspace()
  local home = ws.default_root()
  if visible_file(home, path) then
    return home
  end

  local dir = ws.normalize(vim.fs.dirname(path))
  return ws.find_vcs_root(dir) or dir
end

---Return this tab's browsing root, adapting it only for an outside file.
function M.root_dir(answered)
  local root = current_filesystem_root()
  if root and not may_look(root, answered) then
    root = nil
  end
  local path = current_file()
  if path then
    return root_for_file(path, root)
  end
  return root or workspace().default_root()
end

-- Wait for the files that opening the tree looks at. Returns those that have answered, or
-- nil if the user gave up on the file of the buffer or on the given root. A key also ends
-- the wait for the present root or for a file entered before. The tree then opens with what
-- has answered.
local function wait_to_open(root)
  local ready = require("nvim_workspace.core.ready")
  local name = current_name()
  local needed, present = { name }, nil
  if type(root) == "string" then
    needed[#needed + 1] = vim.fs.normalize(root)
  else
    present = current_filesystem_root()
  end
  local answered = ready.wait_for(needed, { present })
  if not answered then
    return nil
  end
  local gave_up = false
  -- Whether `path` answers, now or after a wait.
  local function answers(path)
    if not answered[path] and not gave_up then
      local more = ready.wait_for({ path })
      gave_up = not more
      answered = vim.tbl_extend("force", answered, more or {})
    end
    return answered[path]
  end

  if present then
    answers(present)
  end
  if name and has_scope(name) then
    return answered
  end
  -- The last file is the newest one that is there. An older one, which may be on a dead
  -- mount, is of no interest then.
  local tab = vim.api.nvim_get_current_tabpage()
  local names = entered[tab] or {}
  for i = #names, 1, -1 do
    if answers(names[i]) and has_scope(names[i]) then
      return answered
    end
  end
  local last = last_files[tab]
  if last and not answers(last) then
    -- After a key it still counts if it answers at once.
    answered = vim.tbl_extend("force", answered, ready.wait_for({}, { last }) or {})
  end
  return answered
end

-- Nil if the file does not answer and the user pressed a key.
function M.context_root()
  if not require("nvim_workspace.core.ready").wait_for_buffer() then
    return nil
  end
  local ws = workspace()
  return ws.canonical(ws.repo_root(ws.current_buffer_dir()))
end

function M.reveal_file(root, path, answered)
  path = path or M.remember_current_file() or M.last_file(answered)
  if type(path) ~= "string" or path == "" then
    return nil
  end

  root = root or current_filesystem_root()
  if not uv.fs_stat(path) then
    return nil
  end
  return visible_file(root, path)
end

function M.open(root, opts)
  opts = opts or {}
  local answered = wait_to_open(root)
  if not answered then
    return
  end
  root = workspace().normalize(root or M.root_dir(answered))
  local policy = M.filesystem_policy(root)
  M.apply_filesystem_policy(policy)

  require("neo-tree.command").execute({
    source = "filesystem",
    action = opts.action,
    toggle = opts.toggle,
    -- Explicit false prevents Neo-tree from inferring an outside reveal from
    -- follow_current_file, including when an explicit Home root was requested.
    reveal = false,
    reveal_file = opts.reveal ~= false and M.reveal_file(root, nil, answered) or nil,
    dir = root,
  }, policy)
end

function M.prompt_for_root(default_root)
  workspace().prompt_for_dir(default_root or M.context_root(), function(root)
    M.open(root, { action = "focus" })
  end, { prompt = "Explorer root: " })
end

function M.filesystem_mappings()
  return {
    -- Match the picker scope controls: broad HOME, workspace root, or an
    -- explicitly prompted directory.
    ["<C-r>"] = function()
      M.open(workspace().default_root(), { action = "focus" })
    end,
    ["<C-w>"] = function()
      local root = M.context_root()
      if root then
        M.open(root, { action = "focus" })
      end
    end,
    ["<C-d>"] = function()
      local root = M.context_root()
      if root then
        M.prompt_for_root(root)
      end
    end,
  }
end

function M.remember_current_file()
  local path = current_file()
  if path then
    local tab = vim.api.nvim_get_current_tabpage()
    last_files[tab], entered[tab] = path, nil
  end
  return path
end

-- The last file of this tab.
function M.last_file(answered)
  local tab = vim.api.nvim_get_current_tabpage()
  local names = entered[tab] or {}
  entered[tab] = nil
  for i = #names, 1, -1 do
    if may_look(names[i], answered) and has_scope(names[i]) then
      last_files[tab] = names[i]
      break
    end
  end
  local last = last_files[tab]
  return last and may_look(last, answered) and last or nil
end

local function note_current_file()
  local path = current_name()
  if not path then
    return
  end
  local tab = vim.api.nvim_get_current_tabpage()
  local names = vim.tbl_filter(function(name)
    return name ~= path
  end, entered[tab] or {})
  names[#names + 1] = path
  if #names > max_entered then
    table.remove(names, 1)
  end
  entered[tab] = names
end

-- The root of the tree of this tab if it is open beside the files, and its state.
function M.open_tree_root()
  local ok_manager, manager = pcall(require, "neo-tree.sources.manager")
  local ok_renderer, renderer = pcall(require, "neo-tree.ui.renderer")
  if not ok_manager or not ok_renderer then
    return
  end

  local ok_state, state = pcall(manager.get_state, "filesystem")
  if not ok_state or type(state) ~= "table" or type(state.path) ~= "string" or state.path == "" then
    return
  end
  if
    state.current_position == "float"
    or state.current_position == "current"
    or not renderer.window_exists(state)
  then
    return
  end
  return state.path, state
end

-- Let an open tree follow the current file, once that has answered.
function M.reveal_open_tree()
  reveal_scheduled = false

  local path = current_name()
  local root = path and M.open_tree_root()
  if not root then
    return
  end
  require("nvim_workspace.core.ready").ask({ path, root }, function(answered)
    if
      answered[path]
      and answered[root]
      and current_name() == path
      and M.open_tree_root() == root
    then
      M.reveal_now()
    end
  end, reveal_limit_ms)
end

function M.reveal_now()
  local path = M.remember_current_file()
  if not path then
    return
  end

  local _, state = M.open_tree_root()
  local ok_command, command = pcall(require, "neo-tree.command")
  if not state or not ok_command then
    return
  end

  local root = root_for_file(path, state.path)
  local visible = M.reveal_file(root, path)
  -- Scans can replace the tree while a reveal is pending. Its cursor window
  -- may already be gone even though the sidebar itself still exists.
  local node
  if state.tree then
    local ok_node, selected = pcall(state.tree.get_node, state.tree)
    node = ok_node and selected or nil
  end
  if root == state.path and (not visible or node and node:get_id() == visible) then
    return
  end

  -- Use the sidebar's actual position so another source/position cannot absorb
  -- this command, and keep focus in the editor throughout the transition.
  command.execute({
    source = "filesystem",
    position = state.current_position,
    action = "show",
    reveal = false,
    reveal_file = visible,
    dir = root,
  })
end

function M.schedule_reveal_open_tree()
  if reveal_scheduled then
    return
  end

  reveal_scheduled = true
  vim.defer_fn(M.reveal_open_tree, 150)
end

function M.setup_follow_autocmd()
  if vim.g.nvim_workspace_neotree_follow_autocmd then
    return
  end
  vim.g.nvim_workspace_neotree_follow_autocmd = true

  local group = vim.api.nvim_create_augroup("nvim_workspace_neotree_follow", { clear = true })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = group,
    callback = function()
      for tab in pairs(last_files) do
        if not vim.api.nvim_tabpage_is_valid(tab) then
          last_files[tab] = nil
        end
      end
      for tab in pairs(entered) do
        if not vim.api.nvim_tabpage_is_valid(tab) then
          entered[tab] = nil
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
    group = group,
    callback = function()
      note_current_file()
      M.schedule_reveal_open_tree()
    end,
  })
end

function M.setup_manager_patch()
  local ok, manager = pcall(require, "neo-tree.sources.manager")
  if not ok then
    M.setup_follow_autocmd()
    return
  end

  if not manager._nvim_workspace_symlink_reveal_patched then
    local original = manager.get_path_to_reveal
    if type(original) == "function" then
      -- Neo-tree compares paths as strings when following buffers, so map the
      -- current buffer into the tree's visible root before those prefix checks.
      manager.get_path_to_reveal = function(include_terminals)
        local path = original(include_terminals)
        if not path then
          return nil
        end
        return M.reveal_file(current_filesystem_root(), path)
      end
      manager._nvim_workspace_symlink_reveal_patched = true
    end
  end

  if type(manager.navigate) == "function" and not manager._nvim_workspace_policy_patched then
    local original_navigate = manager.navigate
    -- Commands, keymaps, and refreshes all flow through manager.navigate().
    -- Patch that boundary so the large-root policy cannot be bypassed by an
    -- alternate Neo-tree entry point.
    manager.navigate = function(state_or_source_name, path, path_to_reveal, callback, async)
      local state = type(state_or_source_name) == "table" and state_or_source_name or nil
      if state == nil and state_or_source_name == "filesystem" then
        local ok_state, current_state = pcall(manager.get_state, "filesystem")
        if ok_state then
          state = current_state
        end
      end

      apply_filesystem_state_policy(state, path or (state and state.path))
      return original_navigate(state_or_source_name, path, path_to_reveal, callback, async)
    end
    manager._nvim_workspace_policy_patched = true
  end

  M.setup_follow_autocmd()
end

return M
