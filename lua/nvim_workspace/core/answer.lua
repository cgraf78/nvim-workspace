-- Ask the language servers of a buffer, and wait for those that cannot answer yet.
--
-- Internal module of navigation.

local M = {}
local lsp = require("nvim_workspace.core.lsp")
local uv = require("nvim_workspace.core.uv")

local tick_ms = 200
local notice_ms = 500
local limit_ms = 10000
-- Ask a server again that knew nothing while it was busy.
local again_ms = 500
-- Between two parts of its work, a server is not busy for a moment.
local pause_ms = 1000
-- Errors that mean "ask again": ContentModified and ServerCancelled.
local transient = { [-32801] = true, [-32802] = true }
local max_retries = 5

local function now()
  return uv.hrtime() / 1e6
end

local function ids(clients)
  return table.concat(
    vim.tbl_map(function(client)
      return client.id or 0
    end, clients),
    " "
  )
end

local function is_transient(results)
  for _, response in pairs(results) do
    local err = type(response) == "table" and response.err
    if type(err) == "table" and transient[err.code] then
      return true
    end
  end
  return false
end

--- Ask until there is an answer: `done(results)`, with an empty table if the servers know
--- nothing, and with nil if there is no answer in time.
---
--- `opts.late(name)` is called once when the time is over. A server that has the question
--- can still answer after that, and `done` gets the answer.
---
--- `opts.clients()` returns the clients to ask, `opts.request(done)` asks all of them, and
--- `opts.found(results)` says whether an answer has something. `opts.coming()` returns the
--- name of a server that is still starting, or nil. Without `opts.patient`, the first
--- answer counts, and a server that is not there yet is not waited for.
---
--- Returns a function that gives up.
function M.ask(opts, done)
  local begun, noticed, late, closed = now(), false, false, false
  local timer = assert(uv.new_timer())
  -- The clients of the open request, and of the last one that was answered.
  local open, answered, answered_at
  local request, retries, busy_at = 0, 0, nil
  local waiting_for

  local function clear()
    -- A command line is where the message was, and has replaced it.
    if noticed and not late and vim.fn.mode() ~= "c" then
      vim.api.nvim_echo({ { "" } }, false, {})
    end
  end

  local function close()
    if closed then
      return false
    end
    closed = true
    timer:close()
    clear()
    return true
  end

  local function finish(...)
    if close() then
      done(...)
    end
  end

  -- The name of what is worth waiting for, or nil.
  local function pending(clients)
    if not opts.patient or late then
      return nil
    end
    for _, client in ipairs(clients) do
      if lsp.is_busy(client) then
        busy_at, waiting_for = now(), client.name
        return waiting_for
      end
    end
    if busy_at and now() - busy_at < pause_ms then
      return waiting_for
    end
    local coming = opts.coming()
    waiting_for = coming or waiting_for
    return coming
  end

  local function name_of(clients)
    if waiting_for then
      return waiting_for
    end
    -- Which of them has not answered is not known.
    return table.concat(
      vim.tbl_map(function(client)
        return client.name
      end, clients),
      ", "
    )
  end

  local step

  local function send(clients)
    request = request + 1
    local this = request
    open = ids(clients)
    opts.request(function(results)
      if closed or this ~= request then
        return
      end
      if retries < max_retries and not opts.found(results) and is_transient(results) then
        -- The next step asks again.
        open, retries = nil, retries + 1
        return
      end
      open, answered, answered_at = nil, open, now()
      if opts.found(results) then
        for _, client in ipairs(clients) do
          -- One that is still at it can know something now and nothing a moment later.
          if not lsp.is_busy(client) and opts.found({ [client.id] = results[client.id] }) then
            lsp.settle(client)
          end
        end
        finish(results)
      else
        step()
      end
    end)
  end

  step = function()
    if closed then
      return
    end
    local clients = opts.clients()
    local asked = ids(clients)
    -- A request is lost when one of its servers ends, or when another one comes before all
    -- have answered: Neovim counts the answers.
    if open and open ~= asked then
      open, request = nil, request + 1
    end
    if not open then
      local name = pending(clients)
      local due = answered ~= asked
      if not due and name then
        due = now() - answered_at >= again_ms
      elseif not due and busy_at then
        -- What it said while it was busy does not count.
        due = answered_at <= busy_at
      end
      if #clients > 0 and due then
        send(clients)
      elseif not name then
        finish({})
      end
    end
    if closed then
      return
    end

    local waited = now() - begun
    if waited >= limit_ms and not late then
      clear()
      late = true
      opts.late(name_of(clients))
      if not open then
        finish(nil)
      end
    elseif waited >= notice_ms and not noticed and not late then
      noticed = true
      vim.api.nvim_echo({ { M.waiting_text(name_of(clients)) } }, false, {})
      vim.cmd.redraw()
    end
  end

  timer:start(tick_ms, tick_ms, vim.schedule_wrap(step))
  step()
  return close
end

function M.waiting_text(name)
  return "Waiting for " .. (name ~= "" and name or "the language server") .. " ..."
end

return M
