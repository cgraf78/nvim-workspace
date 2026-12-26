-- MRU file list: session-visited files first, then plugin-persisted recent
-- files from previous sessions, then oldfiles (cross-session via shada).
-- ShaDa does not keep buffers deleted before exit in v:oldfiles, so the
-- plugin-owned list preserves the "I opened this file recently" signal across
-- normal buffer-closing workflows.
--
-- Internal module: picker modules consume this directly; host configs should
-- interact with recent files through the public pickers.
--
-- Showing the list and saving it never touch the files in it: one of them on a
-- slow or dead mount would stop the editor. `M.watch` shows what is remembered,
-- asks a helper process about the files, and tells the picker what changed.

local M = {}
local checker = require("nvim_workspace.core.checker")
local scope = require("nvim_workspace.picker.scope")
local workspace = require("nvim_workspace.core.workspace")

-- Session-visited files always outrank oldfiles (cross-session) so the picker
-- prioritizes what you're actively working on over yesterday's context.
local session_files = {}
local session_set = {}
-- Buffers for a file that does not exist yet.
local unwritten = {}
local persisted_files = nil
-- Whether there is something new to save: about the order, and from the helper.
local order_changed = false
local answers_changed = false
local max_session_files = 200
-- Older files only fill the list up to this many.
local max_files = 100
local group = vim.api.nvim_create_augroup("nvim_workspace_recent", { clear = true })

-- What the helper said last: whether a file exists, and by root its name in a
-- picker, or false if it does not belong there.
local exists = {}
local visible = {}
-- A new round begins when a real file buffer is entered. Until then the answers
-- of this round count: about the file, and by root about its name.
local round = 1
local checked = {}
local answered = {}

local function store_path()
  if
    type(vim.env.NVIM_WORKSPACE_RECENT_FILE) == "string"
    and vim.env.NVIM_WORKSPACE_RECENT_FILE ~= ""
  then
    return vim.env.NVIM_WORKSPACE_RECENT_FILE
  end
  -- Tests and one-off headless probes often use -i NONE to disable editor
  -- state. Respect that boundary so they do not read the user's real MRU file.
  if vim.o.shadafile == "NONE" then
    return nil
  end
  return vim.fn.stdpath("state") .. "/nvim-workspace/recent.json"
end

local function names_in(root)
  visible[root] = visible[root] or {}
  return visible[root]
end

-- Return the files in the store, all that is in it, and whether it could be read.
local function read_store()
  local ok_read, lines = pcall(vim.fn.readfile, store_path() or "")
  local ok, stored = pcall(vim.json.decode, ok_read and table.concat(lines, "\n") or "")
  stored = ok and type(stored) == "table" and stored or {}
  local readable = type(stored.files) == "table"
  local files, seen = {}, {}
  for _, name in ipairs(readable and stored.files or {}) do
    if #files >= max_session_files then
      break
    end
    if type(name) == "string" and name ~= "" and not seen[name] then
      seen[name] = true
      files[#files + 1] = name
    end
  end
  return files, stored, readable
end

local function load_persisted()
  if persisted_files then
    return persisted_files
  end
  local stored
  persisted_files, stored = read_store()
  -- The last known answers, so that the first list of this session is already
  -- right unless something has changed since.
  for _, name in ipairs(type(stored.missing) == "table" and stored.missing or {}) do
    if type(name) == "string" and exists[name] == nil then
      exists[name] = false
    end
  end
  local names = names_in(workspace.default_root())
  for name, shown in pairs(type(stored.names) == "table" and stored.names or {}) do
    if type(shown) == "string" and names[name] == nil then
      names[name] = shown
    end
  end
  return persisted_files
end

-- The remembered files in their order. Leaves out those known to be missing,
-- except in `ask`, which has all that a list of this length depends on.
local function remembered()
  local files, seen, ask = {}, {}, {}
  local function add(name, open)
    if type(name) ~= "string" or name == "" or seen[name] then
      return
    end
    seen[name] = true
    ask[#ask + 1] = name
    if open or exists[name] ~= false then
      files[#files + 1] = name
    end
  end

  for _, name in ipairs(session_files) do
    add(name, true)
  end
  for _, name in ipairs(load_persisted()) do
    add(name)
  end
  for _, name in ipairs(vim.v.oldfiles) do
    if #files >= max_files then
      break
    end
    add(name)
  end
  return files, ask
end

-- The files of this session, then the older ones.
local function files_to_save()
  local files, seen = {}, {}
  local function add(name, keep)
    if keep and not seen[name] and #files < max_session_files then
      seen[name] = true
      files[#files + 1] = name
    end
  end
  for _, name in ipairs(session_files) do
    -- A file that was gone for a while can be back by now, so the next editor asks.
    add(name, exists[name] or not unwritten[name])
  end
  for _, name in ipairs(load_persisted()) do
    add(name, exists[name] ~= false)
  end
  return files
end

local function save_persisted()
  if not order_changed and not answers_changed then
    return
  end

  local path = store_path()
  if not path then
    return
  end

  -- Another editor may have saved a newer order meanwhile. Without files of its own,
  -- this one has nothing to say about that. But it can be in the middle of writing.
  local files, _, readable = read_store()
  if order_changed or not readable then
    files = files_to_save()
  end

  local missing, names = {}, vim.empty_dict()
  local shown = names_in(workspace.default_root())
  local _, all = remembered()
  for _, name in ipairs(all) do
    if exists[name] == false then
      missing[#missing + 1] = name
    elseif shown[name] and shown[name] ~= name then
      names[name] = shown[name]
    end
  end

  local dir = vim.fs.dirname(path)
  if dir and dir ~= "" then
    vim.fn.mkdir(dir, "p")
  end
  local stored = { version = 1, files = files, missing = missing, names = names }
  local ok_write, write_result = pcall(vim.fn.writefile, { vim.json.encode(stored) }, path)
  if not ok_write or write_result ~= 0 then
    return
  end

  persisted_files = files
  order_changed, answers_changed = false, false
end

vim.api.nvim_create_autocmd("BufEnter", {
  group = group,
  callback = function(args)
    -- Only real file buffers belong in the MRU list. Special buffers often have
    -- synthetic names that cannot be searched or previewed as files.
    if not vim.api.nvim_buf_is_valid(args.buf) or vim.bo[args.buf].buftype ~= "" then
      return
    end
    local name = vim.api.nvim_buf_get_name(args.buf)
    if name == "" then
      return
    end
    if session_set[name] then
      for i, f in ipairs(session_files) do
        if f == name then
          table.remove(session_files, i)
          break
        end
      end
    end
    table.insert(session_files, 1, name)
    session_set[name] = true
    if #session_files > max_session_files then
      local dropped = table.remove(session_files)
      session_set[dropped] = nil
    end
    round = round + 1
    order_changed = true
  end,
})

-- Neovim itself says whether an open buffer has a file.
vim.api.nvim_create_autocmd({ "BufNewFile", "BufReadPost", "BufWritePost" }, {
  group = group,
  callback = function(args)
    local name = vim.api.nvim_buf_get_name(args.buf)
    local new = args.event == "BufNewFile"
    unwritten[name] = new or nil
    if not new then
      exists[name] = true
    end
  end,
})

vim.api.nvim_create_autocmd("VimLeavePre", {
  group = group,
  callback = save_persisted,
})

--- The remembered files below `root` for a picker, at once and in their order.
---
--- `watch.paths` are their names in the picker, and `watch.set` has them as keys.
--- A file that nobody has asked about yet is in it if its name alone says that it
--- belongs there. `watch:confirmed()` returns only the files that exist for certain.
--- `on_change(watch, new_list)` runs on the main loop when the answers of the helper
--- change either of them, with `new_list` if it is `paths`. Close the watch with the
--- picker.
function M.watch(root, on_change)
  local watch = { checker = checker.start() }
  local names = names_in(root)
  answered[root] = answered[root] or {}
  local rounds = answered[root]
  local asked = {}
  local update

  local function list()
    local files, ask = remembered()
    local paths, set, sure = {}, {}, {}
    for _, name in ipairs(files) do
      local shown = names[name]
      if shown == nil then
        shown = scope.lexical_path(root, name)
      end
      if shown and not set[shown] then
        set[shown] = true
        paths[#paths + 1] = shown
        if watch.checker.gone or checked[name] == round and exists[name] then
          sure[#sure + 1] = shown
        end
      end
    end
    return paths, set, sure, ask
  end

  function update()
    local paths, set, sure, ask = list()
    local new_list = not vim.deep_equal(paths, watch.paths)
    local changed = new_list or not vim.deep_equal(sure, watch.sure)
    watch.paths, watch.set, watch.sure = paths, set, sure
    for _, name in ipairs(ask) do
      if rounds[name] ~= round and not asked[name] then
        asked[name] = true
        local at = round
        watch.checker:ask({ op = "path", root = root, path = name }, function(answer)
          if answer and answer.exists ~= nil then
            local known = { exists[name], names[name] }
            exists[name], checked[name] = answer.exists, at
            if answer.visible ~= nil then
              names[name] = answer.visible
            end
            if not answer.more then
              rounds[name] = at
            end
            answers_changed = answers_changed or known[1] ~= exists[name] or known[2] ~= names[name]
          end
          if not watch.scheduled then
            -- Answers come in batches; one look at the end of each is enough.
            watch.scheduled = true
            vim.schedule(function()
              watch.scheduled = false
              if watch.closed then
                return
              end
              local is_changed, is_new_list = update()
              if is_changed then
                on_change(watch, is_new_list)
              end
            end)
          end
        end)
      end
    end
    return changed, new_list
  end

  function watch:confirmed()
    return self.sure
  end

  --- Call back once the file can be read quickly, with whether it exists.
  function watch:prepare(path, callback)
    if self.closed then
      -- Telescope can bring a closed picker back.
      vim.schedule(function()
        callback(true)
      end)
      return
    end
    self.checker:ask({ op = "read", path = path }, function(answer)
      callback(not answer or answer.exists ~= false)
    end)
  end

  function watch:close()
    self.closed = true
    self.checker:close()
  end

  update()
  return watch
end

return M
