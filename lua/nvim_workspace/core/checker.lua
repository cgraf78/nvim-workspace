-- File checks in a process of their own.
--
-- A file on a sleeping disk, a cloud mount, or a dead network mount can take
-- seconds to answer, and nobody can tell from its path. Asking on the main
-- thread stops the editor. Asking through libuv's threads stops it when it
-- quits, because libuv waits for them, and four such files block every other
-- file operation until then. So a helper asks: a Neovim without configuration
-- that runs `checker_worker.lua`, and that nobody waits for.
--
-- Internal module of the pickers.

local M = {}
local uv = require("nvim_workspace.core.uv")

local grace_ms = 2000
local worker = vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/checker_worker.lua"

-- Android runs the programs of Termux through its linker. `v:progpath` names that one
-- then, and termux-exec keeps the real program in the environment.
local function program(progpath)
  if not progpath:match("/linker[%d]*$") then
    return progpath
  end
  return vim.env.TERMUX_EXEC__PROC_SELF_EXE or vim.fn.exepath("nvim")
end

function M.command(progpath)
  return {
    program(progpath or vim.v.progpath),
    "--headless",
    "-u",
    "NONE",
    "-i",
    "NONE",
    "-n",
    "-l",
    worker,
  }
end

local function environment()
  local env = vim.fn.environ()
  -- Each stuck file holds one thread, and must not hold up the others.
  env.UV_THREADPOOL_SIZE = "128"
  local list = {}
  for name, value in pairs(env) do
    list[#list + 1] = name .. "=" .. value
  end
  return list
end

--- Start a helper. `checker:ask(request, callback)` calls back on the main loop
--- with the answer, or with nil when there is none because the helper is gone. An
--- answer with `more` is followed by another one.
--- `checker:close()` ends the helper; no callback runs after that.
---
--- Requests, see `checker_worker.lua`:
--- - `{ op = "path", root, path }`: `{ exists, visible }`
--- - `{ op = "read", path }`: `{ exists }`, once the file can be read quickly
function M.start()
  local checker = { waiting = {} }
  local last_id = 0
  local answers = {}
  local rest = ""
  local process

  local function deliver()
    local ready = answers
    answers = {}
    for _, answer in ipairs(ready) do
      local callback = checker.waiting[answer.id]
      if not answer.more then
        checker.waiting[answer.id] = nil
      end
      if callback then
        callback(answer)
      end
    end
  end

  local function give_up()
    checker.gone = true
    local waiting = checker.waiting
    checker.waiting = {}
    for _, callback in pairs(waiting) do
      callback(nil)
    end
  end

  local stdin, stdout = assert(uv.new_pipe()), assert(uv.new_pipe())

  local function close_pipes()
    for _, pipe in ipairs({ stdin, stdout }) do
      if not pipe:is_closing() then
        pipe:close()
      end
    end
  end

  local command = M.command()
  -- Before 0.9, `-l` starts an ordinary editor, which would never answer.
  local spawn = vim.fn.has("nvim-0.9") == 1 and uv.spawn or function() end
  process = spawn(command[1], {
    args = vim.list_slice(command, 2),
    env = environment(),
    stdio = { stdin, stdout, nil },
    -- In a session of its own: Ctrl-C and the end of the terminal are not for it,
    -- and it keeps no mount busy with its directory.
    detached = true,
    cwd = "/",
    hide = true,
  }, function()
    -- Not before: libuv would no longer collect it, and it would stay as a zombie.
    process:close()
    vim.schedule(function()
      deliver()
      give_up()
      close_pipes()
    end)
  end)

  if not process then
    checker.gone = true
    close_pipes()
  else
    -- None of these keeps the editor alive.
    process:unref()
    stdin:unref()
    stdout:unref()
    stdout:read_start(function(_, data)
      if not data then
        return
      end
      local lines = vim.split(rest .. data, "\n", { plain = true })
      rest = table.remove(lines)
      local first = #answers == 0
      for _, line in ipairs(lines) do
        local ok, answer = pcall(vim.json.decode, line)
        if ok and type(answer) == "table" then
          answers[#answers + 1] = answer
        end
      end
      if first and #answers > 0 then
        vim.schedule(deliver)
      end
    end)
  end

  function checker:ask(request, callback)
    if self.closed then
      return
    end
    if self.gone then
      vim.schedule(function()
        if not self.closed then
          callback(nil)
        end
      end)
      return
    end
    last_id = last_id + 1
    self.waiting[last_id] = callback
    request.id = last_id
    stdin:write(vim.json.encode(request) .. "\n")
  end

  function checker:close()
    if self.closed then
      return
    end
    self.closed = true
    self.waiting = {}
    -- It ends when its input does. One that is stuck gets no more time than it takes
    -- to start, and it holds nothing that needs saving.
    close_pipes()
    if process and not process:is_closing() then
      local timer = assert(uv.new_timer())
      timer:unref()
      timer:start(grace_ms, 0, function()
        timer:close()
        if not process:is_closing() then
          process:kill("sigkill")
        end
      end)
    end
  end

  return checker
end

return M
