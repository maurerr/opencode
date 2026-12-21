#!/bin/sh
# Launch the armv7 native client and its colocated Node server.
# Default: run the TUI client; it starts/uses the local server via OPENCODE_TS_BIN.
# Server only: ./launch.sh server [serve options]
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
export OPENCODE_TS_BIN="$here/opencode"

if [ "${1:-}" = server ]; then
  shift
  exec "$here/opencode" serve "$@"
fi

exec "$here/opencode-native" "$@"
