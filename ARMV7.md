# OpenCode for armv7

This fork builds OpenCode for 32-bit ARM hard-float Linux (armv7), which upstream does not ship. The `armv7` branch is
upstream's `dev` plus the `armv7/` build tooling and its workflows; `dev` mirrors upstream. No upstream source file is
changed: the build adapts upstream's release tag from the outside.

## Releases

Each upstream release `vX.Y.Z` gets a release `vX.Y.Z-armv7` here with `opencode-vX.Y.Z-linux-armv7.tar.gz`. Extract it
and run `./launch.sh`; its `README.txt` covers the rest.

- The TUI is the Rust client, `opencode-native`, built static for `armv7-unknown-linux-musleabihf`.
- The server is OpenCode's TypeScript server as a Node bundle (`build-node.ts --bundle-only --skip-web-ui`, on the
  `latest` channel so the release's version and channel match upstream's), run by Node 22 `linux-armv7l`. Node ships
  with its glibc loader and libraries, so the target system needs no glibc.
- The native modules the server loads are ARM builds: node-pty (the `@lydell/node-pty` API, which has no armv7
  build), `@parcel/watcher` rebuilt for VFPv3-D16 (the published armv7 build needs VFPv4), and ripgrep's static
  musl build.
- The Rust client and native addons target ARMv7-A/VFPv3-D16 without NEON. The bundled official armv7l Node runtime
  requires NEON, so devices need ARMv7 hard-float with NEON (including the Turris Cortex-A9). The build rejects
  VFPv4-dependent components.
- The OpenTUI library comes from the `opentui` fork's `vX.Y.Z-armv7` release for the version the tag pins.

Not included: the browser web UI, the persistent PTY helper and fast file search (no armv7 builds).

## Building locally

`armv7/build.sh` runs the same stages as CI. Needs bun (the version in `package.json`), rustup, Zig,
`cargo-zigbuild`, Docker with armv7 emulation (`docker run --privileged --rm tonistiigi/binfmt --install arm`), and
`qemu-arm-static` for the smoke test.

```sh
git clone --branch v2.6.6 --depth 1 https://github.com/anomalyco/opencode src
SRC=$PWD/src TAG=v2.6.6 OPENTUI_LIB_DIR=/path/to/opentui-native-armv7 armv7/build.sh all
# -> armv7-work/opencode-v2.6.6-linux-armv7.tar.gz
```

## Automation

- `armv7 sync` (nightly): disables upstream's workflows in this fork, mirrors upstream `dev` and its tags, and
  rebases `armv7` onto it. If that fails, it opens an issue.
- `armv7 release` (hourly tag poll, after each sync, or by hand with a tag): checks upstream's stable semver tags,
  builds the newest one if `<tag>-armv7` does not exist, smoke-tests it under qemu as a Cortex-A9 (server start,
  API, native client), and publishes `<tag>-armv7`.

The sync needs a `SYNC_TOKEN` secret: a token with Contents and Workflows write access to this fork, because the
mirrored commits change workflow files, which the default `GITHUB_TOKEN` may not push.
