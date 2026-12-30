local M = {}

local uv = require("nvim_workspace.core.uv")

-- A server that Neovim turns on for a file comes a moment after the file. Later than this,
-- it does not want the file.
local start_ms = 2000
-- One that something else starts can first ask another program for the project.
local other_start_ms = 10000
-- A server that has just started can know nothing before it says that it is busy.
local fresh_ms = 2000
-- One that is still starting or loading after this will not be done soon.
local load_ms = 5 * 60 * 1000

-- When a buffer got its file type, when a client got its first buffer, and when it was
-- first looked at here.
local opened, attached, seen = {}, {}, {}
-- Clients that have shown a definition while they were not busy. Many are busy again later,
-- with a check of the project after each save for example, and know as much as before.
local settled = {}

local function now()
  return uv.hrtime() / 1e6
end

function M.get_clients(opts)
  if vim.lsp and type(vim.lsp.get_clients) == "function" then
    return vim.lsp.get_clients(opts)
  end

  if vim.lsp and type(vim.lsp.get_active_clients) == "function" then
    return vim.lsp.get_active_clients(opts)
  end

  return {}
end

--- Note when files and servers come, for coming(). A file that is open already counts as
--- new, because this can be loaded after it.
function M.watch()
  local group = vim.api.nvim_create_augroup("nvim_workspace_servers", { clear = true })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    callback = function(args)
      opened[args.buf] = now()
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(args)
      opened[args.buf] = nil
    end,
  })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(args)
      local id = args.data and args.data.client_id
      if id and not attached[id] then
        attached[id] = now()
      end
    end,
  })
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and not opened[bufnr] then
      opened[bufnr] = now()
    end
  end
end

local function is_loading_for_long(client)
  seen[client.id] = seen[client.id] or attached[client.id] or now()
  return now() - seen[client.id] >= load_ms
end

local function program_of(client)
  local cmd = client.config and client.config.cmd
  return type(cmd) == "table" and vim.fs.basename(cmd[1]) or nil
end

-- The name of a server that Neovim can still start for this file type, or nil. Neovim
-- before 0.12 does not tell.
local function turned_on(filetype, has_come)
  if type(vim.lsp.get_configs) ~= "function" then
    return nil
  end
  for _, config in ipairs(vim.lsp.get_configs({ enabled = true, filetype = filetype })) do
    local program = type(config.cmd) == "table" and config.cmd[1]
    if
      -- The others have started together with the file, or do not want it.
      type(config.root_dir) == "function"
      and not has_come(function(client)
        return client.name == config.name
      end)
      and (not program or vim.fn.executable(program) == 1)
    then
      return config.name
    end
  end
  return nil
end

--- The name of a server that is still starting for the buffer, or nil if none is.
--- `programs` has the program of the server for each type of file whose server something
--- else than vim.lsp.enable() starts.
---
--- Another server that is there already says nothing about this: a linter can come first.
function M.coming(bufnr, programs)
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].buftype ~= "" then
    return nil
  end
  local started = M.get_clients({ bufnr = bufnr })
  local is_started = {}
  for _, client in ipairs(started) do
    is_started[client.id or client] = true
  end
  -- Neovim leaves out those that are starting, unless asked. Older ones ignore the question.
  for _, client in ipairs(M.get_clients({ bufnr = bufnr, _uninitialized = true })) do
    if not is_started[client.id or client] and not is_loading_for_long(client) then
      return client.name
    end
  end
  local filetype = vim.bo[bufnr].filetype
  local age = opened[bufnr] and now() - opened[bufnr] or math.huge
  if filetype == "" then
    return nil
  end
  local function has_come(is_it)
    return #vim.tbl_filter(is_it, started) > 0
  end
  local program = programs[filetype]
  if program then
    local comes = age < other_start_ms
      and vim.fn.executable(program) == 1
      and not has_come(function(client)
        return client.name == program or program_of(client) == vim.fs.basename(program)
      end)
    return comes and program or nil
  end
  return age < start_ms and turned_on(filetype, has_come) or nil
end

--- Whether an empty answer of the client can mean that it does not know the project yet.
function M.is_busy(client)
  if settled[client.id] or is_loading_for_long(client) then
    return false
  end
  local pending = type(client.progress) == "table" and client.progress.pending
  return type(pending) == "table" and next(pending) ~= nil
    or attached[client.id] ~= nil and now() - attached[client.id] < fresh_ms
end

--- From now on, an empty answer of the client counts.
function M.settle(client)
  settled[client.id] = true
end

return M
