OpenCode @VERSION@ for armv7
=============================

Built from the upstream v@VERSION@ release tag by the mariusd84/opencode fork. Not an official release.

The terminal UI is the Rust client (opencode-native). The server is OpenCode's TypeScript server, bundled for Node
and run by the Node @NODE@ in node/. The browser web UI is not included.

Contents
--------
- opencode-native: the TUI client, static (musl)
- node/: Node @NODE@ for 32-bit ARM, with its glibc loader and libraries in node/glibc/lib
- app/: the OpenCode server bundle and its assets; the node-pty, @parcel/watcher and ripgrep binaries in it are ARM
  builds (their directories keep the x64 names the bundle expects)
- opencode: the OpenCode CLI/server on the bundled Node
- opencode-serve: the server only
- launch.sh: the TUI, starting the bundled server through OPENCODE_TS_BIN
- checksums.sha256: checksums of every file here

Requirements
------------
- 32-bit ARM Linux, hard-float (armhf). The Rust client and native addons target ARMv7-A/VFPv3-D16 without NEON;
  the bundled official armv7l Node runtime requires NEON. Use an ARMv7 hard-float CPU with NEON (including the
  Turris Cortex-A9).
- The system needs no glibc: node/run uses the bundled loader, and the rest is static.

Run
---
  ./launch.sh

Server only, for remote clients:

  OPENCODE_PASSWORD='choose-a-password' ./launch.sh server --hostname 0.0.0.0 --port 4096

After an upgrade, stop the old background server first, or the client keeps using it:

  ./opencode service stop

Limits
------
- Node 22 instead of the Node 26 upstream builds against.
- The persistent PTY helper and fast file search have no armv7 builds and are unavailable.
