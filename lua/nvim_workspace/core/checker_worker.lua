-- The helper process behind `checker.lua`: answers requests about files, one JSON
-- object per line, in any order. It ends when the editor closes its input.
--
-- It runs the plugin's own path rules, so they exist only once. Their file checks
-- are replaced by ones that let other requests go on while they wait.

local source = debug.getinfo(1, "S").source:sub(2)
local lua_dir = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(source)))
package.path = lua_dir .. "/?.lua;" .. lua_dir .. "/?/init.lua;" .. package.path
local uv = require("nvim_workspace.core.uv")

-- Telescope shows no larger files.
local max_read = 25 * 1024 * 1024
local chunk = 1024 * 1024

-- The editor ends this process hard, so leave nothing behind from the start: no
-- server socket and no folder for temporary files.
pcall(vim.fn.serverstop, vim.v.servername)
vim.fn.delete(vim.fs.dirname(vim.fn.tempname()), "d")

-- What to do when the work of a coroutine fails.
local on_failure = {}

local function continue(thread)
  local ok, err = coroutine.resume(thread)
  if not ok and on_failure[thread] then
    on_failure[thread](err)
  end
  if coroutine.status(thread) == "dead" then
    on_failure[thread] = nil
  end
end

local function spawn(work, failed)
  local thread = coroutine.create(work)
  on_failure[thread] = failed
  continue(thread)
end

-- Run `call(callback)` and pause this coroutine until the callback has come.
local function await(call)
  local thread = coroutine.running()
  local answer, paused = nil, false
  call(function(_, value)
    answer = { value }
    if paused then
      vim.schedule(function()
        continue(thread)
      end)
    end
  end)
  if not answer then
    paused = true
    coroutine.yield()
  end
  return answer[1]
end

local files = setmetatable({
  fs_stat = function(path)
    return await(function(done)
      uv.fs_stat(path, done)
    end)
  end,
  fs_realpath = function(path)
    return await(function(done)
      uv.fs_realpath(path, done)
    end)
  end,
}, { __index = uv })
package.loaded["nvim_workspace.core.uv"] = files

local workspace = require("nvim_workspace.core.workspace")
local scope = require("nvim_workspace.picker.scope")
local home = workspace.default_root()

-- Each stuck check holds a thread. So ask only for a few files of a folder at a time,
-- and leave threads free for the preview and the links, whatever happens.
local max_in_folder = 2
local max_checks = tonumber(vim.env.UV_THREADPOOL_SIZE or 4) - 16
local running = 0
local running_in = {}
local queue = {}

local function start_checks()
  local at = 1
  while queue[at] and running < max_checks do
    local folder = queue[at].folder
    if (running_in[folder] or 0) < max_in_folder then
      running = running + 1
      running_in[folder] = (running_in[folder] or 0) + 1
      table.remove(queue, at).done()
    else
      at = at + 1
    end
  end
end

local function check(path)
  local folder = vim.fs.dirname(path)
  await(function(done)
    queue[#queue + 1] = { folder = folder, done = done }
    start_checks()
  end)
  local stat = files.fs_stat(path)
  running = running - 1
  running_in[folder] = running_in[folder] - 1
  start_checks()
  return stat
end

local output = assert(uv.new_pipe())
assert(output:open(1))

local function send(request, answer)
  answer.id = request.id
  output:write(vim.json.encode(answer) .. "\n")
end

local answer_to = {}

local function name_in_picker(request)
  return scope.filter_paths({ request.path }, request.root)[1] or false
end

-- A path outside HOME can have a shorter name through a link in HOME. Following a
-- link can take as long as any other file, so use the ones that have answered, and
-- look again when there are more. `outside` has what was asked, with the last name.
local outside = {}
local links = nil
local links_open = 0
local links_seen = 0
-- Later than `links_open == 0`: the last one also has to be in use.
local links_done = false

local function name_outside(request)
  spawn(function()
    local visible, seen
    repeat
      -- Another link can answer while this looks at files.
      seen = links_seen
      visible = name_in_picker(request)
    until seen == links_seen
    if links_done then
      outside[request] = nil
      send(request, { exists = request.exists, visible = visible })
    elseif visible and outside[request] ~= visible then
      outside[request] = visible
      send(request, { exists = request.exists, visible = visible, more = true })
    end
  end, function()
    outside[request] = nil
    send(request, {})
  end)
end

local function follow_links()
  links = {}
  workspace.set_home_aliases(links)
  for name in vim.fs.dir(home) do
    links[#links + 1] = { name = name }
  end
  links_open = #links
  links_done = links_open == 0
  local scheduled = false
  local function use_links()
    scheduled = false
    links_seen = links_seen + 1
    workspace.set_home_aliases(links)
    links_done = links_open == 0
    for request in pairs(outside) do
      name_outside(request)
    end
  end
  for _, link in ipairs(links) do
    spawn(function()
      link.real = files.fs_realpath(home .. "/" .. link.name)
      links_open = links_open - 1
      if not scheduled and (links_open == 0 or link.real ~= home .. "/" .. link.name) then
        scheduled = true
        vim.schedule(use_links)
      end
    end)
  end
end

--- Whether `path` exists, and its name in a picker for `root`, false if it does not
--- belong there. An answer with `more` is not the last one.
function answer_to.path(request)
  local path = request.path
  -- First, and also when the answer does not matter: the rules below touch the
  -- file on the main thread, which is quick once somebody has asked for it.
  request.exists = check(path) ~= nil
  if path:sub(1, #home + 1) == home .. "/" then
    files.fs_stat(request.root)
    send(request, { exists = request.exists, visible = name_in_picker(request) })
    return
  end
  send(request, { exists = request.exists, more = true })
  files.fs_stat(request.root)
  outside[request] = false
  if not links then
    follow_links()
  end
  name_outside(request)
end

-- Folders whose repository markers have been looked at, or those who wait for that.
local marked = {}

-- Look at the markers in `dir`, all at once and only once, and then call `done`.
local function look_for_markers(dir, done)
  if marked[dir] == true then
    done()
    return
  end
  if marked[dir] then
    table.insert(marked[dir], done)
    return
  end
  marked[dir] = { done }
  local open = #workspace.vcs_markers
  for _, marker in ipairs(workspace.vcs_markers) do
    spawn(function()
      files.fs_stat(dir .. "/" .. marker)
      open = open - 1
      if open == 0 then
        local waiting = marked[dir]
        marked[dir] = true
        for _, call in ipairs(waiting) do
          call()
        end
      end
    end)
  end
end

--- Look at a file and at what root detection looks at: the markers of repositories in
--- the folders above it. For `ready.lua`; the answer says only that all is known now.
function answer_to.touch(request)
  -- First the file alone: on a dead mount nothing else may take up threads.
  local stat = check(request.path)
  local dir = stat and stat.type == "directory" and request.path or vim.fs.dirname(request.path)
  local open = 1
  local function one_done()
    open = open - 1
    if open == 0 then
      send(request, {})
    end
  end
  repeat
    open = open + 1
    look_for_markers(dir, one_done)
    local parent = vim.fs.dirname(dir)
    local top = parent == dir
    dir = parent
  until top
  files.fs_realpath(request.path)
  one_done()
end

--- Where the links in HOME lead, in the order of the folder. The last answer has all.
function answer_to.links(request)
  local entries, open = {}, 0
  for name in vim.fs.dir(home) do
    entries[#entries + 1] = { name = name }
  end
  local function answer()
    local found = vim.tbl_filter(function(entry)
      return entry.real and entry.real ~= home .. "/" .. entry.name
    end, entries)
    send(request, { links = found, more = open > 0 or nil })
  end
  open = #entries
  local healthy = false
  for _, entry in ipairs(entries) do
    spawn(function()
      entry.real = files.fs_realpath(home .. "/" .. entry.name)
      open = open - 1
      if open == 0 or healthy then
        answer()
      end
    end)
  end
  -- What is known soon, for the case that one of them never answers.
  uv.new_timer():start(30, 0, function()
    healthy = true
    if open > 0 then
      answer()
    end
  end)
  if open == 0 then
    answer()
  end
end

--- Read a file, so that the editor finds it in memory.
function answer_to.read(request)
  local stat = files.fs_stat(request.path)
  if not stat or stat.type ~= "file" or stat.size > max_read then
    send(request, { exists = stat ~= nil })
    return
  end
  local fd = await(function(done)
    uv.fs_open(request.path, "r", 0, done)
  end)
  if fd then
    local at = 0
    repeat
      local data = await(function(done)
        uv.fs_read(fd, chunk, at, done)
      end)
      at = at + #(data or "")
    until not data or #data == 0 or at >= stat.size
    await(function(done)
      uv.fs_close(fd, done)
    end)
  end
  send(request, { exists = true })
end

local input = assert(uv.new_pipe())
assert(input:open(0))

local function handle(line)
  local request = vim.json.decode(line)
  spawn(function()
    answer_to[request.op](request)
  end, function()
    send(request, {})
  end)
end

local rest = ""
input:read_start(function(err, data)
  if err or not data then
    -- A normal end would wait for files that do not answer.
    uv.kill(uv.os_getpid(), "sigkill")
    return
  end
  local lines = vim.split(rest .. data, "\n", { plain = true })
  rest = table.remove(lines)
  vim.schedule(function()
    for _, line in ipairs(lines) do
      handle(line)
    end
  end)
end)

while true do
  vim.wait(60 * 60 * 1000, function() end, 60 * 1000)
end
