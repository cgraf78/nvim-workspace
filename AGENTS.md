# AGENTS.md

## About

nvim-workspace is a standalone, Telescope-based Neovim plugin for workspace
navigation: recent-first file and grep pickers, root switching, Neo-tree,
session, LazyGit, shell-LSP, and navigation policy. It is host-neutral; the
consuming Neovim config supplies site-specific policy through `setup()`
callbacks.

## Layout

- `lua/nvim_workspace/init.lua`: the public top-level API.
- Public optional modules: `neo_tree`, `session`, `lazygit`, `shell`,
  `navigation` (all under `lua/nvim_workspace/`).
- `lua/nvim_workspace/core/` and `lua/nvim_workspace/picker/`: internal.
  Tests call them directly; host configs must not.
- `plugin/nvim-workspace.lua`: defines `:WorkspaceFiles` and `:WorkspaceGrep`.
- `doc/nvim-workspace.txt`: the `:help nvim-workspace-api` reference.
- `examples/`: copyable specs, executed by `tests/examples-test`.
- `tests/`: one `*-test` script per area, sharing `tests/helpers.sh`.

## Invariants

- A public API change updates `doc/nvim-workspace.txt` and the README's
  Public API list together.
- Stay host-neutral: no dot-, bare-repo-, or site-specific behavior built in.
  Add a callback hook instead (see `lua/nvim_workspace/config.lua`).
- The README's Setup snippet is `examples/lazy.lua` minus its header comment,
  and `tests/examples-test` asserts that file's dependencies, setup options,
  and mappings; change all three together.
- The pickers and the saving of the recent list never touch a remembered file on the main
  thread or through libuv's threads, which Neovim waits for at exit. Only the
  helper process (`core/checker.lua`) does. `tests/recent-test` records any other
  look at a file on its mount that does not answer. `fnamemodify(path, ":p")` and
  `expand(path)` also touch the file.
- Keys, sessions, the explorer, and `root_dir()` look at files with plain calls. Ask
  `core/ready.lua` first: `wait_for()` inside a key press, which any key ends, and
  `ask()` everywhere else. Following a definition waits only `key_press_ms` inside the
  key press and goes on with `ask()`. Name only the files that the key needs, and leave
  out what has not answered. Quitting waits only while answers come in.
- A program that can take long runs with a callback. Host detectors can do so through
  `opts.callback` in `workspace.in_background()`.

## Testing

- `tests/run` is the local and CI entry point (`make test` is an alias).
- Requirements: `nvim` and `python3` (used by `helpers.sh` and several suites).
  The `rg` integration cases skip when `rg` is absent (no CI profile
  installs ripgrep, so most legs skip them), and the fd/rg runtime cases in
  `picker-test` skip under Neovim older than 0.10, which some distro legs
  ship. No suite needs `fd`.
- `tests/neo-tree-integration-test` runs only when neo-tree.nvim, nui.nvim,
  plenary.nvim, and nvim-web-devicons exist under
  `~/.local/share/nvim/lazy` (or the
  `NVIM_WORKSPACE_TEST_PLUGIN_ROOT` and `NVIM_WORKSPACE_TEST_*_DIR`
  overrides), and otherwise skips, as in the shell matrix. The CI job `Neo-tree
  integration` runs it with pinned plugins and Neovim. With
  `NVIM_WORKSPACE_TEST_PLUGIN_ROOT` set, a missing plugin is a failure.
- CI runs the shared shell matrix (macOS, CentOS Stream, Arch, Debian,
  Ubuntu, WSL, Fedora, Alpine) with profiles `base,lua,neovim,python`, and
  Termux with `base,neovim,python`. Termux has no standalone `lua` (lua54 and
  Neovim's lua51 conflict there), so tests must run Lua through `nvim`.
- `stylua --check lua plugin` and `selene lua` pass today but are not
  CI-gated; keep them clean.

## Test isolation

- Each `*-test` file loads `tests/lib/clean-env.sh` as its first command. It
  starts the suite once more with listed variables only, a `HOME` below which
  nothing can exist, no live tmux or Herdr server and, on Linux, no way to
  become root. The file comes from `test-start/` of cgraf78/actions by
  `consumer-ci/sync.sh`; never edit the copy. A variable that the tests need
  belongs into `tests/lib/clean-env.conf`. CI refuses a changed copy and a suite
  that does not load it first.
- `_nvim_lua` runs `nvim --headless --noplugin -u NONE -i NONE` with an
  explicit `package.path`; never load the developer's config or ShaDa.
  Each invocation owns its XDG directories, runtime socket, and native log.
  Pass shell fixture paths to `_set_fixture_paths` and use
  `fixture_paths.<name>` in Lua snippets so their paths pass as data.
- Scratch files go under `${TMPDIR:-/tmp}/nvim-workspace-tests`
  (`_tmpdir`). The Neo-tree integration test also points HOME and the XDG
  dirs at a temporary tree.

## CI and generated files

- CI's ShellCheck job fails on any shell program missing from
  `.github/shellcheck-files.txt` (untracked files included) and on stale
  rows; `tests/run` runs no ShellCheck. Before pushing, run
  `bash <actions checkout at $(cat .github/cgraf78-actions.lock)>/.github/actions/shellcheck-inventory/run.sh "$PWD" .github/shellcheck-files.txt`.
- `.github/cgraf78-actions.lock` and every `uses: cgraf78/actions/...@sha`
  move together, only via `consumer-ci/sync.sh <this checkout>` run from
  cgraf78/actions at the target SHA. The `cgraf78/actions sync` job checks
  them.
- `retry-infrastructure.yml` keys on the workflow name `Tests`; don't rename
  it.

## Release

None; users track `main`.
