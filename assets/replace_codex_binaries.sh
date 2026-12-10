#!/bin/sh
# Replace the two locally built Codex binaries in the installation selected by
# the `codex` command. The command may come from a package-manager installation
# or from the standalone installer.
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
  CODEX_BIN    Codex command or path to inspect; default: codex from PATH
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

CODEX_COMMAND=${CODEX_BIN:-codex}
case "$CODEX_COMMAND" in
    */*) ;;
    *) CODEX_COMMAND=$(command -v "$CODEX_COMMAND") || die 'cannot find codex in PATH; set CODEX_BIN to its path' ;;
esac
[ -f "$CODEX_COMMAND" ] && [ -r "$CODEX_COMMAND" ] \
    || die "cannot read the Codex command: $CODEX_COMMAND"
CODEX_COMMAND_REAL=$(realpath -- "$CODEX_COMMAND") \
    || die "cannot resolve the Codex command: $CODEX_COMMAND"

resolve_platform_root() {
    # Resolve from this entry point's dependencies, independent of global Node
    # modules or inherited Node options.
    NODE_OPTIONS= NODE_PATH= node --no-global-search-paths - "$1" "$PLATFORM_PACKAGE" <<'NODE'
const path = require("path");
const { createRequire } = require("module");

const entrypoint = process.argv[2];
const packageName = process.argv[3];
const requireFromCodex = createRequire(entrypoint);

try {
  const packageJson = requireFromCodex.resolve(`${packageName}/package.json`);
  process.stdout.write(path.dirname(packageJson));
} catch {
  process.exit(1);
}
NODE
}

is_elf() {
    [ "$(LC_ALL=C od -An -tx1 -N4 -- "$1" | tr -d ' \n')" = 7f454c46 ]
}

STAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_TAG=$STAMP.$$

backup_file() {
    original=$1
    backup=$original.bak.$BACKUP_TAG
    cp -pP -- "$original" "$backup" \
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
    if ! mv -fT -- "$temporary" "$target"; then
        rm -f -- "$temporary"
        die "cannot install $target"
    fi
    say "installed: $target"
}

replace_binaries() (
    codex_target=$1
    host_target=$2
    [ -f "$codex_target" ] || die "missing installed binary: $codex_target"
    [ "$CODEX_SOURCE" != "$codex_target" ] || die "source and destination are the same: $codex_target"
    if [ -n "$host_target" ]; then
        [ -f "$host_target" ] || die "missing installed host: $host_target"
        [ "$HOST_SOURCE" != "$host_target" ] || die "source and destination are the same: $host_target"
    fi

    backup_file "$codex_target"
    if [ -n "$host_target" ]; then
        backup_file "$host_target"
        install_binary "$HOST_SOURCE" "$host_target"
    fi
    install_binary "$CODEX_SOURCE" "$codex_target"
)

say "Codex command: $CODEX_COMMAND"
if is_elf "$CODEX_COMMAND_REAL"; then
    # The visible command links through `current` to the selected release.
    # The actual binary's sibling is the host even when there is no PATH shim.
    NATIVE_HOST=${CODEX_COMMAND_REAL%/*}/codex-code-mode-host
    if [ ! -f "$NATIVE_HOST" ]; then
        say "No companion code-mode host found: $NATIVE_HOST"
        NATIVE_HOST=
    fi
    replace_binaries "$CODEX_COMMAND_REAL" "$NATIVE_HOST"

    DAEMON_ROOT=$CODEX_HOME_VALUE/packages/app-server-daemon/current
    if [ -f "$DAEMON_ROOT/bin/codex" ]; then
        DAEMON_CODEX=$(realpath -- "$DAEMON_ROOT/bin/codex")
    elif [ -f "$DAEMON_ROOT/codex" ]; then
        DAEMON_CODEX=$(realpath -- "$DAEMON_ROOT/codex")
    else
        DAEMON_CODEX=
    fi
    if [ -n "$DAEMON_CODEX" ] && [ "$DAEMON_CODEX" != "$CODEX_COMMAND_REAL" ]; then
        DAEMON_HOST=${DAEMON_CODEX%/*}/codex-code-mode-host
        if [ ! -f "$DAEMON_HOST" ]; then
            say "No companion code-mode host found: $DAEMON_HOST"
            DAEMON_HOST=
        fi
        replace_binaries "$DAEMON_CODEX" "$DAEMON_HOST"
    fi
else
    case "$CODEX_COMMAND_REAL" in
        *.js) CODEX_JS=$CODEX_COMMAND_REAL ;;
        *)
            # pnpm records the entry point in its generated shim. Some shims
            # instead quote the entry point in the command they launch.
            CODEX_JS=$(sed -n 's/^# cmd-shim-target=//p' "$CODEX_COMMAND_REAL" | head -n 1)
            if [ -z "$CODEX_JS" ]; then
                CODEX_JS=$(sed -nE "s/.*[\"']([^\"']*\/[@]openai\/codex\/bin\/codex\.js)[\"'].*/\1/p" \
                    "$CODEX_COMMAND_REAL" | head -n 1)
            fi
            ;;
    esac
    [ -n "$CODEX_JS" ] || die "unrecognized Codex command: $CODEX_COMMAND; set CODEX_BIN to codex.js or the native binary"
    [ -f "$CODEX_JS" ] || die "Codex entry point does not exist: $CODEX_JS"
    CODEX_JS=$(realpath -- "$CODEX_JS")
    command -v node >/dev/null 2>&1 || die 'node is required to locate the platform package'
    PLATFORM_ROOT=$(resolve_platform_root "$CODEX_JS") || die "cannot resolve platform package $PLATFORM_PACKAGE"
    VENDOR_BIN=$PLATFORM_ROOT/vendor/$TARGET_TRIPLE/bin
    say "Platform package: $PLATFORM_ROOT"
    replace_binaries "$VENDOR_BIN/codex" "$VENDOR_BIN/codex-code-mode-host"
fi

say 'done'
