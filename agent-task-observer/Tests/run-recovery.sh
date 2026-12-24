#!/bin/bash
set -euo pipefail
umask 077
src=$(cd "$(dirname "$0")/.." && pwd -P)
module=${XTERM_MODULE:?Set XTERM_MODULE to a local Playwright xtermModule JS file}
daemon=${1:-$HOME/.codex/packages/app-server-daemon/current/bin/codex}
[[ -f "$module" && -x "$daemon" ]] || exit 2
lab=$(mktemp -d /private/tmp/ato-p8.XXXXXXXX)
[[ "$lab" == /private/tmp/ato-p8.???????? ]] || exit 2
echo "Test root: $lab"
mkdir -p "$lab/isolated/tmp"
cd "$src"
export TMPDIR="$lab/isolated/tmp/"
swiftc -parse-as-library DataCollector.swift CodexRecovery.swift PermissionBridge.swift Tests/GuardProbe.swift -lsqlite3 -o "$lab/GuardProbe"
cd "$lab/isolated"
env -i HOME="$PWD" CFFIXED_USER_HOME="$PWD" TMPDIR="$TMPDIR" CODEX_HOME="$PWD/.codex" \
 STALL=1 XTERM_MODULE="$module" TEST_DAEMON_BINARY="$daemon" TERM=xterm-256color TERM_PROGRAM=iTerm.app \
 PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin GIT_ALLOW_PROTOCOL=file \
 HTTP_PROXY=http://127.0.0.1:1 HTTPS_PROXY=http://127.0.0.1:1 NO_PROXY=localhost,127.0.0.1 \
 python3 -I -B -u "$src/Tests/shared_cli.py"
