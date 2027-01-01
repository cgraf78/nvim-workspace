-- Find out whether files answer before code that needs them runs on the main thread.
--
-- Path rules, root detection, and Neo-tree look at files with plain calls. Those take
-- microseconds, unless a mount sleeps or is dead: then they stop the editor. So the
-- helper of `checker.lua` looks at the same files first. Once they have answered, the
-- plain calls are quick, and their results are what they always were.
--
-- Internal module of navigation, sessions, and the explorer.

local M = {}
local checker = require("nvim_workspace.core.checker")
local uv = require("nvim_workspace.core.uv")
local workspace = require("nvim_workspace.core.workspace")

-- What is only nice to know, like a link in HOME, keeps nothing back for longer.
local optional_ms = 100
-- A person does not notice a wait up to here.
local quiet_ms = 150
local notice_ms = 500
local limit_ms = 20000
M.quiet_ms, M.notice_ms, M.limit_ms = quiet_ms, notice_ms, limit_ms
-- How long following a definition holds the key for all its steps together. With what
-- Neovim needs for the key itself, this stays below the 100 ms that a person notices.
M.key_press_ms = 80
-- `getchar()` never runs dry while `:normal` or a macro feeds it.
local max_keys = 200
-- Several questions about the same files belong to one key press. What has just answered
-- does so again.
local fresh_ms = 2000
local last_answer = {}

local function now()
  return uv.hrtime() / 1e6
end

--- Look at `paths`, and at the folders above them. `callback(answered)` gets a set of
--- those that have answered, after all have or after `limit` ms. It hardly waits for
--- those in `optional`. Code that runs then must leave out what is not in the set.
--- Without a helper all are: then the caller waits as it would without this module.
--- Returns a function that gives up, without a callback, and the set as it grows.
function M.ask(paths, callback, limit, optional)
  local helper = checker.start()
  local timer = assert(uv.new_timer())
  local answered, open, optional_open = {}, 0, 0
  local links = workspace.home_links_wanted() and {} or nil
  local closed, hurried = false, false

  local function close()
    if not closed then
      closed = true
      timer:close()
      helper:close()
    end
  end

  local function finish()
    if closed then
      return
    end
    close()
    if links and links.entries then
      workspace.set_home_aliases(links.entries, links.done)
    end
    callback(answered)
  end

  local function wait_at_most(ms)
    timer:stop()
    timer:start(ms, 0, vim.schedule_wrap(finish))
  end

  local function check_done()
    if closed or open > 0 then
      return
    end
    if optional_open == 0 and (not links or links.done) then
      finish()
    elseif not hurried then
      hurried = true
      wait_at_most(optional_ms)
    end
  end

  wait_at_most(limit or limit_ms)
  if links then
    helper:ask({ op = "links" }, function(answer)
      links.entries = answer and answer.links or links.entries
      links.done = not answer or not answer.more
      check_done()
    end)
  end
  local asked = {}
  local function touch(path, count)
    if type(path) ~= "string" or path:sub(1, 1) ~= "/" or asked[path] then
      return
    end
    asked[path] = true
    count(1)
    helper:ask({ op = "touch", path = path }, function()
      answered[path] = true
      last_answer[path] = now()
      count(-1)
      check_done()
    end)
  end
  for _, path in ipairs(paths) do
    touch(path, function(change)
      open = open + change
    end)
  end
  for _, path in ipairs(optional or {}) do
    touch(path, function(change)
      optional_open = optional_open + change
    end)
  end
  if open == 0 then
    vim.schedule(check_done)
  end
  return close, answered
end

-- Whether a key or a click is waiting. It is used up: whoever types while nothing
-- happens wants to stop this, and does not mean the text of the file. Letting go of
-- the mouse button belongs to the click that is being handled.
function M.interrupted()
  local found = false
  for _ = 1, max_keys do
    if vim.fn.getchar(1) == 0 then
      break
    end
    local key = vim.fn.keytrans(vim.fn.getcharstr(0))
    if key ~= "" and not key:find("Release") and not key:find("Drag") and key ~= "<MouseMove>" then
      found = true
    end
  end
  return found
end

local current

--- Wait for `start(done)` inside the key press that needs it, so that keys typed
--- meanwhile go where they would have gone. `start` returns a function that gives up.
--- After a moment any key ends the wait, and later a message says so. Returns whether
--- it finished, and what `done` was called with.
function M.wait(start, what)
  if current then
    current.cancelled = true
  end
  local state = {}
  current = state
  local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  local stop = start(function(answer)
    state.done, state.answer = true, answer
  end)
  local begun, noticed = now(), false

  while not state.done and not state.cancelled do
    local _, why = vim.wait(
      noticed and 50 or now() - begun < quiet_ms and quiet_ms or 20,
      function()
        return state.done or state.cancelled or false
      end,
      1
    )
    local waited = now() - begun
    if state.done then
      break
    end
    if why == -2 or waited >= quiet_ms and M.interrupted() or waited >= limit_ms then
      state.cancelled = true
      if waited >= limit_ms then
        vim.notify(what .. ": no answer", vim.log.levels.WARN, { title = "Workspace" })
      end
    elseif not noticed and waited >= notice_ms then
      noticed = true
      vim.api.nvim_echo({ { what .. " ... any key cancels" } }, false, {})
      vim.cmd.redraw()
    end
  end

  if current == state then
    current = nil
  end
  if noticed then
    vim.api.nvim_echo({ { "" } }, false, {})
  end
  if state.cancelled then
    if stop then
      stop()
    end
    return false
  end
  -- Something else may have closed or changed the window meanwhile.
  local same = vim.api.nvim_get_current_win() == win and vim.api.nvim_get_current_buf() == buf
  return same, state.answer
end

--- The set of `paths` and `optional`, if all of them answered a moment ago, or nil.
function M.known(paths, optional)
  local answered, all_fresh = {}, not workspace.home_links_wanted()
  for _, list in ipairs({ paths, optional or {} }) do
    for _, path in ipairs(list) do
      if last_answer[path] and now() - last_answer[path] < fresh_ms then
        answered[path] = true
      elseif path:sub(1, 1) == "/" then
        all_fresh = false
      end
    end
  end
  return all_fresh and answered or nil
end

--- `wait()` for `paths`, and hardly for those in `optional`. Returns the set of those
--- that have answered, or nil if the user gave up.
function M.wait_for(paths, optional)
  local answered = M.known(paths, optional)
  if answered then
    return answered
  end
  last_answer = {}
  local same, found = M.wait(function(done)
    return M.ask(paths, done, limit_ms + 1000, optional)
  end, "Looking at the file")
  return same and found or nil
end

--- `wait_for()` the file of the current buffer or, without one, the current directory.
function M.wait_for_buffer()
  local name = vim.bo.buftype == "" and vim.api.nvim_buf_get_name(0) or ""
  return M.wait_for({ name:sub(1, 1) == "/" and name or vim.fn.getcwd() }) ~= nil
end

return M
