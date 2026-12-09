#!/bin/sh
# Replace the two locally built Codex binaries and reconnect the platform
# package's code-mode wrapper to the binary installed under CODEX_HOME.
#
# Expected files next to this script:
#   codex
#   codex-code-mode-host

set -eu

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

say() {
    printf '%s\n' "$*"
}

usage() {
    cat >&2 <<'EOF'
Usage: replace_codex_binaries.sh

The script expects these two executable files next to itself:
  codex
  codex-code-mode-host

Environment overrides:
  CODEX_HOME   Codex home; default: $HOME/.codex
  CODEX_BIN    Codex command to inspect; default: codex from PATH
EOF
    exit 2
}

[ "${1-}" = "" ] || usage

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) \
    || die "cannot determine the script directory"

CODEX_SOURCE=$SCRIPT_DIR/codex
HOST_SOURCE=$SCRIPT_DIR/codex-code-mode-host

[ -f "$CODEX_SOURCE" ] || die "missing source binary: $CODEX_SOURCE"
[ -f "$HOST_SOURCE" ] || die "missing source binary: $HOST_SOURCE"

# The rebuilt binaries may have lost their executable bit while being copied
# out of an archive. They are binaries, so install them with mode 0755 below.

if [ -n "${CODEX_HOME-}" ]; then
    CODEX_HOME_VALUE=$CODEX_HOME
else
    [ -n "${HOME-}" ] || die 'CODEX_HOME is unset and HOME is unavailable'
    CODEX_HOME_VALUE=$HOME/.codex
fi

DAEMON_BIN=$CODEX_HOME_VALUE/packages/app-server-daemon/current/bin
DAEMON_CODEX=$DAEMON_BIN/codex
DAEMON_HOST=$DAEMON_BIN/codex-code-mode-host

# [ -d "$DAEMON_BIN" ] || die "daemon bin directory does not exist: $DAEMON_BIN"

case "$(uname -s):$(uname -m)" in
    Linux:x86_64)
        TARGET_TRIPLE=x86_64-unknown-linux-musl
        PLATFORM_PACKAGE=@openai/codex-linux-x64
        ;;
    Linux:aarch64|Linux:arm64)
        TARGET_TRIPLE=aarch64-unknown-linux-musl
        PLATFORM_PACKAGE=@openai/codex-linux-arm64
        ;;
    *)
        die "unsupported platform: $(uname -s) $(uname -m)"
        ;;
esac

# Resolve the JS entry point used by the currently selected `codex` command.
# This works with pnpm/npm shims as well as a direct symlink to codex.js.
if [ -n "${CODEX_BIN-}" ]; then
    CODEX_COMMAND=$CODEX_BIN
else
    CODEX_COMMAND=$(command -v codex 2>/dev/null || true)
fi
[ -n "$CODEX_COMMAND" ] || die 'cannot find codex in PATH; set CODEX_BIN explicitly'

CODEX_JS=
case "$CODEX_COMMAND" in
    *.js)
        CODEX_JS=$CODEX_COMMAND
        ;;
esac

if [ -z "$CODEX_JS" ] && [ -r "$CODEX_COMMAND" ]; then
    # pnpm's generated shim contains this exact marker.
    CODEX_JS=$(sed -n 's/^# cmd-shim-target=//p' "$CODEX_COMMAND" | head -n 1)

    # npm/bun shims commonly contain a quoted absolute path instead.
    if [ -z "$CODEX_JS" ]; then
        CODEX_JS=$(sed -nE "s/.*[\"']([^\"']*\/[@]openai\/codex\/bin\/codex\.js)[\"'].*/\1/p" \
            "$CODEX_COMMAND" | head -n 1)
    fi
fi

[ -n "$CODEX_JS" ] || die "cannot locate @openai/codex/bin/codex.js from $CODEX_COMMAND"
[ -f "$CODEX_JS" ] || die "Codex entry point does not exist: $CODEX_JS"

CODEX_JS=$(realpath "$CODEX_JS")

# Ask Node to perform the same optional-dependency resolution as Codex itself.
# This avoids assumptions about pnpm's store layout or npm's global prefix.
command -v node >/dev/null 2>&1 || die 'node is required to locate the platform package'
if ! PLATFORM_ROOT=$(node - "$CODEX_JS" "$PLATFORM_PACKAGE" <<'NODE'
const path = require("path");
const { createRequire } = require("module");

const entrypoint = process.argv[2];
const packageName = process.argv[3];
const requireFromCodex = createRequire(entrypoint);

try {
  const packageJson = requireFromCodex.resolve(`${packageName}/package.json`);
  process.stdout.write(path.dirname(packageJson));
} catch {
  process.stdout.write(path.dirname(path.dirname(entrypoint)));
}
NODE
); then
    die "cannot resolve platform package $PLATFORM_PACKAGE"
fi

VENDOR_BIN=$PLATFORM_ROOT/vendor/$TARGET_TRIPLE/bin
VENDOR_CODEX=$VENDOR_BIN/codex
VENDOR_HOST=$VENDOR_BIN/codex-code-mode-host

[ -d "$VENDOR_BIN" ] || die "vendor bin directory does not exist: $VENDOR_BIN"
[ -e "$VENDOR_CODEX" ] || die "vendor codex binary does not exist: $VENDOR_CODEX"
[ -e "$VENDOR_HOST" ] || die "vendor host entry does not exist: $VENDOR_HOST"

STAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_TAG=$STAMP.$$

backup_file() {
    original=$1
    [ -e "$original" ] || [ -L "$original" ] || return 0
    backup=$original.bak.$BACKUP_TAG
    cp -p -- "$original" "$backup" \
        || die "cannot back up $original to $backup"
    say "backup: $backup"
}

install_binary() {
    source=$1
    target=$2
    temporary=$(mktemp "$target.tmp.XXXXXX") \
        || die "cannot create temporary file beside $target"

    if ! cp -- "$source" "$temporary" || ! chmod 755 "$temporary"; then
        rm -f -- "$temporary"
        die "cannot prepare $target"
    fi
    if ! mv -f -- "$temporary" "$target"; then
        rm -f -- "$temporary"
        die "cannot install $target"
    fi
    say "installed: $target"
}

# Produce one safely quoted shell word for the generated vendor wrapper.
shell_quote() {
    printf "'"
    printf '%s' "$1" | sed "s/'/'\\\\''/g"
    printf "'"
}

install_wrapper() {
    temporary=$(mktemp "$VENDOR_HOST.tmp.XXXXXX") \
        || die "cannot create temporary wrapper beside $VENDOR_HOST"
    quoted_host=$(shell_quote "$DAEMON_HOST")

    if ! {
        printf '%s\n' '#!/usr/bin/env bash'
        printf 'RUST_LOG="${RUST_LOG:-debug}" exec %s "$@"\n' "$quoted_host"
    } >"$temporary" || ! chmod 755 "$temporary"; then
        rm -f -- "$temporary"
        die "cannot prepare wrapper $VENDOR_HOST"
    fi
    if ! mv -f -- "$temporary" "$VENDOR_HOST"; then
        rm -f -- "$temporary"
        die "cannot install wrapper $VENDOR_HOST"
    fi
    say "installed wrapper: $VENDOR_HOST -> $DAEMON_HOST"
}

say "Codex command: $CODEX_COMMAND"
say "Platform package: $PLATFORM_ROOT"
say "CODEX_HOME: $CODEX_HOME_VALUE"

# # Keep both installation locations consistent. The vendor host entry is a
# # wrapper on purpose: it delegates to the daemon package's current host.
# backup_file "$DAEMON_CODEX"
# backup_file "$DAEMON_HOST"
backup_file "$VENDOR_CODEX"
backup_file "$VENDOR_HOST"

# install_binary "$CODEX_SOURCE" "$DAEMON_CODEX"
# install_binary "$HOST_SOURCE" "$DAEMON_HOST"
install_binary "$CODEX_SOURCE" "$VENDOR_CODEX"
install_binary "$HOST_SOURCE" "$VENDOR_HOST"
# install_wrapper

say 'done'
