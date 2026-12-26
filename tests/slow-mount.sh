# shellcheck shell=bash

# A mount that does not answer, for tests that set `SLOW` to a folder on it.
#
# The helper process gets nothing about files in it until `open_gate()`, and any look at
# them from the editor itself is recorded in `looked`, whichever function does it. Put
# `$SLOW_MOUNT_LUA` in front of a snippet, after calling `_slow_mount` once.

# shellcheck disable=SC2016,SC2034 # Lua, used by the tests
SLOW_MOUNT_LUA='
local looked = {}
local SLOW = vim.env.SLOW
local function open_gate()
  assert((vim.uv or vim.loop).fs_open(vim.env.SLOW_GATE, "r+", 0))
end
if SLOW then
  local checker = require("nvim_workspace.core.checker")
  local command = checker.command()
  table.insert(command, 2, "--cmd")
  table.insert(command, 3, "luafile " .. vim.env.SLOW_WORKER)
  checker.command = function()
    return vim.deepcopy(command)
  end
  local function watch_calls(from, calls)
    for _, call in ipairs(calls) do
      local original = from[call]
      from[call] = function(path, ...)
        if type(path) == "string" and path:find(SLOW, 1, true) then
          looked[#looked + 1] = call
        end
        return original(path, ...)
      end
    end
  end
  watch_calls(require("nvim_workspace.core.uv"), {
    "fs_stat", "fs_lstat", "fs_realpath", "fs_access", "fs_open", "fs_scandir", "fs_readlink",
  })
  watch_calls(vim.fn, {
    "expand", "fnamemodify", "filereadable", "isdirectory", "resolve", "glob", "getftype", "readfile",
  })
end
'

# Set `SLOW_DIR`, a folder for more helper scripts.
_slow_mount() {
  SLOW_DIR=$(_realpath "$(_tmpdir)")
  export SLOW_WORKER="$SLOW_DIR/worker.lua" SLOW_GATE="$SLOW_DIR/gate"
  # With io_uring, which some versions of libuv use, opening the pipe below never waits.
  export UV_USE_IO_URING=0
  # A pipe that nobody writes to holds each look at such a file, and a thread with it,
  # as a dead mount does.
  mkfifo "$SLOW_GATE"
  cat >"$SLOW_WORKER" <<'LUA'
local uv, slow, gate = vim.uv or vim.loop, vim.env.SLOW, vim.env.SLOW_GATE
local fs_open = uv.fs_open
for _, call in ipairs({ "fs_stat", "fs_realpath", "fs_open" }) do
  local original = uv[call]
  uv[call] = function(path, ...)
    local arguments = { path, ... }
    if not (type(path) == "string" and path:find(slow, 1, true)) then
      return original(path, ...)
    end
    fs_open(gate, "r", 0, function(_, fd)
      uv.fs_close(fd)
      original(unpack(arguments))
    end)
  end
end
LUA
}
