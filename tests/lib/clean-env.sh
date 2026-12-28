#!/usr/bin/env bash
# clean-env.sh — start a test with nothing of the person who runs it.
#
# Shared by the cgraf78 repositories and copied into them by consumer-ci/sync.sh
# of cgraf78/actions. Change it there, never in a copy. What belongs to one
# repository is in clean-env.conf beside the copy.
#
#   . "$(dirname "$0")/lib/clean-env.sh" || exit 1
#                                     first command of a Bash suite
#   clean-env.sh --run PROGRAM [ARG...]
#                                     any other test, such as a Python one
#   clean-env.sh PROGRAM [ARG...]     cargo's runner (.cargo/config.toml): cleans
#                                     test binaries, and leaves `cargo run` alone
#
# A test started this way
#   - inherits the variables listed here and in clean-env.conf, and no other.
#     One that sees the whole environment can print a credential of its caller.
#   - has a HOME below which nothing can exist, until it sets one of its own. The
#     home of the caller is in TEST_HOST_HOME, to look for an installed tool.
#   - reaches no running tmux or Herdr server, browser or session bus by default.
#   - cannot become root, on Linux and where setpriv works. For a test that root
#     starts, this changes nothing.
#
# It is started again through `env -i` because unsetting is not enough: exported
# functions, variables with names that Bash cannot address and /proc/PID/environ
# would keep their values. `exec` keeps the process ID, so TEST_ENV_CLEAN_PID
# proves that this very process was started clean, and the mark of a parent never
# counts.
#
# What it does not do: OpenSSH looks up the home of the account, not HOME. A test
# that starts it needs `-F` and files of its own.
#
# Keep this file compatible with Bash 3.2, and use no program besides env and
# setpriv, because a test can choose its PATH.

_clean_env_names=(
  # Shell, user and language. SHLVL must stay: without it Bash can take a
  # child for a remote login and load ~/.bashrc, which sets everything again.
  CDPATH COLORTERM LANG LANGUAGE LC_ALL LC_COLLATE LC_CTYPE LC_MESSAGES
  LC_MONETARY LC_NUMERIC LC_TIME LOCALE_ARCHIVE LOCPATH LOGNAME NO_COLOR PATH
  SHELL SHLVL TERM TMPDIR TZ USER
  # Platform.
  ANDROID_DATA ANDROID_ROOT DEVELOPER_DIR PREFIX SDKROOT TERMUX_VERSION
  TERMUX_EXEC__PROC_SELF_EXE WSL_DISTRO_NAME WSL_INTEROP
  # Continuous integration, and what the shared workflows tell a test of the tools
  # that they installed. Without that, a check of such a tool would only skip.
  CI CI_TMUX_FLOOR CI_TMUX_FLOOR_EXACT CI_TMUX_PINNED_BIN CI_TMUX_PINNED_RELEASE
  CI_TMUX_PINNED_VERSION CI_WEZTERM_PINNED_BIN CI_WEZTERM_PINNED_GUI
  CI_WEZTERM_PINNED_RELEASE CI_WEZTERM_PINNED_VERSION GITHUB_ACTIONS MISE_GLOBAL_CONFIG_FILE
  MISE_GLOBAL_CONFIG_ROOT MISE_LOCKED MISE_TRUSTED_CONFIG_PATHS RUNNER_OS
  RUNNER_TEMP
  # Where tool managers keep the programs behind their shims, and Rust.
  ASDF_DATA_DIR CARGO_HOME MISE_CACHE_DIR MISE_CONFIG_DIR MISE_DATA_DIR
  MISE_STATE_DIR RUSTUP_HOME VOLTA_HOME
  # What cargo sets for a test binary, and what changes how one runs.
  CARGO CARGO_BUILD_JOBS CARGO_INCREMENTAL CARGO_MANIFEST_DIR CARGO_NET_OFFLINE
  CARGO_PKG_NAME CARGO_PKG_VERSION CARGO_TARGET_DIR CARGO_TERM_COLOR
  LD_LIBRARY_PATH LLVM_PROFILE_FILE RUSTFLAGS RUSTUP_TOOLCHAIN RUST_BACKTRACE
  RUST_MIN_STACK RUST_TEST_THREADS
)

# The folders of a tool manager that sets no variable, below the caller's home.
# Of two for one variable, the last that exists counts.
_clean_env_folders=(
  ASDF_DATA_DIR=.asdf CARGO_HOME=.cargo MISE_CACHE_DIR=.cache/mise
  MISE_CACHE_DIR=Library/Caches/mise MISE_CONFIG_DIR=.config/mise
  MISE_DATA_DIR=.local/share/mise MISE_STATE_DIR=.local/state/mise
  RUSTUP_HOME=.rustup VOLTA_HOME=.volta
)

# Live services with a default that a missing variable would fall back to. tmux
# goes to /tmp when the folder does not exist; /dev/null exists and holds none.
_clean_env_closed=(
  TMUX_TMPDIR=/dev/null HERDR_SOCKET_PATH=/dev/null/herdr.sock
  HERDR_CLIENT_SOCKET_PATH=/dev/null/herdr-client.sock BROWSER=false
  DBUS_SESSION_BUS_ADDRESS=disabled:
)

_clean_env_prefixes=()

_clean_env_fail() {
  printf 'clean-env.sh: %s\n' "$1" >&2
  return 1
}

# Adds the names of clean-env.conf to _clean_env_names. Its lines are either
# NAME, a variable that these tests get, or PREFIX_*: any other variable of that
# kind from the caller is a mistake. Without this, a switch that nobody listed
# would be dropped without a word, and the test that it asks for would not run.
_clean_env_read_conf() {
  local conf=${BASH_SOURCE[0]%/*}/clean-env.conf line more name
  [[ -r $conf ]] || _clean_env_fail "cannot read $conf" || return
  while IFS= read -r line || [[ -n $line ]]; do
    read -r line more <<<"${line%%#*}"
    case $line${more:+ more} in
      '') ;;
      HOME | TEST_HOST_HOME | TEST_ENV_CLEAN_PID)
        _clean_env_fail "$conf: $line is not for a test to inherit" || return
        ;;
      [!A-Za-z]* | *[!A-Za-z0-9_*]* | *'*'?*)
        _clean_env_fail "$conf: not a variable: $line" || return
        ;;
      *'_*') _clean_env_prefixes+=("${line%?}") ;;
      *'*') _clean_env_fail "$conf: a prefix must end in _*: $line" || return ;;
      *) _clean_env_names+=("$line") ;;
    esac
  done <"$conf"
  for name in "${_clean_env_names[@]}"; do
    case $name in
      *TOKEN* | *KEY* | *SECRET* | *CREDENTIAL* | *PASS* | *AUTH* | *_PAT | *NETRC*)
        _clean_env_fail "$name looks like a credential" || return
        ;;
    esac
  done
}

# Collects the arguments of `env -i` in _clean_env: `NAME=value`, then what the
# test starts through.
_clean_env_collect() {
  local nowhere=/dev/null/home preloads=${LD_PRELOAD:-} temporary=${TMPDIR:-/tmp}
  local exported folder home=${HOME:-} host=${HOME:-} inner=0 name prefix preload

  temporary=${temporary%/}
  _clean_env_read_conf || return
  exported=$'\n'$(compgen -e)$'\n' || return
  # A test that starts another one can give it a HOME and servers of its own.
  # Only a started test sets TEST_HOST_HOME, but its caller could have it by
  # chance, so the HOME must also be one that no person has. On macOS, TMPDIR is
  # a link into /private, and a test can use either name.
  if [[ -n ${TEST_HOST_HOME:-} && $home != "$TEST_HOST_HOME" ]] &&
    [[ $home == "$nowhere" || $home == "$temporary"/?* || $home == "/private$temporary"/?* ]]; then
    inner=1
    host=$TEST_HOST_HOME
  else
    home=$nowhere
  fi
  # What a started test exports for one that it starts goes on to it. A runner
  # tells its suites that way which tools they can use.
  for prefix in ${_clean_env_prefixes[@]+"${_clean_env_prefixes[@]}"}; do
    while IFS= read -r name; do
      [[ $name == "$prefix"* && " ${_clean_env_names[*]} " != *" $name "* ]] || continue
      ((inner)) || _clean_env_fail "$name is set, but clean-env.conf does not list it" || return
      _clean_env_names+=("$name")
    done <<<"$exported"
  done
  _clean_env=("TEST_ENV_CLEAN_PID=$$" "HOME=$home" "TEST_HOST_HOME=$host")

  for name in "${_clean_env_names[@]}"; do
    [[ $exported != *$'\n'"$name"$'\n'* ]] || _clean_env+=("$name=${!name-}")
  done
  for folder in "${_clean_env_folders[@]}"; do
    name=${folder%%=*}
    folder=$host/${folder#*=}
    [[ $exported == *$'\n'"$name"$'\n'* || ! -d $folder ]] || _clean_env+=("$name=$folder")
  done
  for name in "${_clean_env_closed[@]}"; do
    if ((inner)) && [[ $exported == *$'\n'"${name%%=*}"$'\n'* ]]; then
      name=${name%%=*}
      name=$name=${!name-}
    fi
    _clean_env+=("$name")
  done
  if ((inner)); then
    # From a person they name real folders; from a test, those of its own.
    for name in XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_RUNTIME_DIR XDG_STATE_HOME; do
      [[ $exported != *$'\n'"$name"$'\n'* ]] || _clean_env+=("$name=${!name-}")
    done
  fi
  # Termux starts programs through this library. Keep it, but no other preload.
  for preload in ${preloads//:/ }; do
    case $preload in
      /*/libtermux-exec*.so)
        _clean_env+=("LD_PRELOAD=$preload")
        break
        ;;
    esac
  done
  # Where sudo asks for no password, a stand-in for it that a test forgot, or that
  # a program does not use, would otherwise change the machine of whoever runs the
  # tests. Try it first: a refusal must not keep a test from starting.
  if ((EUID != 0)) && setpriv --no-new-privs env >/dev/null 2>&1; then
    _clean_env+=(setpriv --no-new-privs)
  fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  if [[ ${1:-} == --run ]]; then
    shift
  else
    # Cargo also starts `cargo run` through its runner, which should keep the
    # developer's settings. Test binaries end in cargo's hash, and a doctest is
    # called rust_out.
    _clean_env_test_binary='(-[0-9a-f]{16}|^rust_out)$'
    (($# == 0)) || [[ ${1##*/} =~ $_clean_env_test_binary ]] || exec "$@"
  fi
  if (($# == 0)); then
    printf 'usage: %s [--run] PROGRAM [ARG...]\n' "${0##*/}" >&2
    exit 2
  fi
  if [[ $1 == *=* ]]; then
    # `env` would read it as a variable, start nothing and report success.
    printf 'clean-env.sh: cannot start a path that contains "=": %s\n' "$1" >&2
    exit 2
  fi
  _clean_env_collect || exit 1
  # Rustdoc puts several doctests into one program, which starts itself for each,
  # so that one that exits or crashes does not hide the others. It names the
  # program only where cargo has no runner.
  [[ ${1##*/} != rust_out ]] || _clean_env=("RUSTDOC_DOCTEST_BIN_PATH=$1" "${_clean_env[@]}")
  # Cargo tells a test where the programs are that it built for it. The name of the
  # variable ends in that of the program, and Bash cannot read one with a hyphen.
  # Older versions of Bash put the text behind `<<<` into a temporary file, so it
  # must not be the whole environment.
  while IFS= read -r _clean_env_line; do
    [[ -z $_clean_env_line ]] || _clean_env=("$_clean_env_line" "${_clean_env[@]}")
  done <<<"$(env | while IFS= read -r _clean_env_line; do
    [[ $_clean_env_line != CARGO_BIN_EXE_?*=/* ]] || printf '%s\n' "$_clean_env_line"
  done)"
  exec env -i "${_clean_env[@]}" "$@"
fi

if [[ ${TEST_ENV_CLEAN_PID:-} != "$$" ]]; then
  # The options of `bash -eux SUITE` belong to the suite.
  _clean_env_options=$-
  _clean_env_options=${_clean_env_options//[!eux]/}
  _clean_env_collect || exit 1
  # The path stays as it was given: a suite has to cope with a relative one.
  exec env -i "${_clean_env[@]}" "$BASH" \
    ${_clean_env_options:+"-$_clean_env_options"} "$0" "$@" || exit
fi
unset TEST_ENV_CLEAN_PID _clean_env _clean_env_closed _clean_env_folders
unset _clean_env_names _clean_env_prefixes
unset -f _clean_env_collect _clean_env_fail _clean_env_read_conf
