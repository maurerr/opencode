#!/usr/bin/env bash
# Builds an ARMv7 bundle from two independent upstream revisions: the TypeScript server at TAG and the Rust
# opencode-native TUI client at NATIVE_VERSION. The Rust client is static musl; the server runs on the bundled
# Node 26 ARMv7 runtime from the maurerr/node-26 releases (upstream ships no 32-bit ARM builds). The Rust client
# and native addons target ARMv7-A/VFPv3-D16 without NEON. The Node 26 armv7 runtime also uses NEON, so the
# supported device baseline is ARMv7 hard-float + NEON (including the Turris Omnia Cortex-A9).
#
# Usage: build.sh <stage>...   stages: node-bundle client addons node ripgrep pty fff assemble smoke, or all
#
# Environment:
#   SRC              upstream OpenCode server checkout at TAG (required)
#   NATIVE_SRC       upstream opencode-native source checkout at its cli-rs tag (required)
#   TAG              upstream stable server tag, e.g. v2.6.7 (required)
#   NATIVE_VERSION   opencode-native version, e.g. 0.1.0-preview.8 (required)
#   OPENTUI_LIB_DIR  directory with the armv7 libopentui.a and opentui.h for the native client's OpenTUI pin
#   WORK             scratch and output directory (default: ./armv7-work)
#   JOBS             parallel jobs (default: nproc)
#   ARM_IMAGE        armv7 container image that builds the native modules (default: node:22-bookworm; the addons
#                    are compiled against the Node 26 headers via npm_config_target)
#   GLIBC_IMAGE      armv7 container image donating the glibc runtime the Node 26 binary needs (default:
#                    arm32v7/debian:trixie; Node 26 requires GLIBC_2.38+/GLIBCXX_3.4.32)
#   NODE_VERSION     Node version to bundle, e.g. 26.15.1 (default: latest maurerr/node-26 release)
#   NODE_RELEASE_REPO  GitHub repo whose releases provide the Node runtime (default: maurerr/node-26)
#   QEMU             qemu-arm user emulator for the smoke test (default: qemu-arm-static)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
: "${SRC:?SRC must name the upstream OpenCode server checkout}"
: "${NATIVE_SRC:?NATIVE_SRC must name the upstream opencode-native source checkout}"
: "${TAG:?TAG must name the upstream server release tag}"
: "${NATIVE_VERSION:?NATIVE_VERSION must name the opencode-native version}"
SRC=$(cd "$SRC" && pwd)
NATIVE_SRC=$(cd "$NATIVE_SRC" && pwd)
VERSION=${TAG#v}
WORK=$(mkdir -p "${WORK:-$PWD/armv7-work}" && cd "${WORK:-$PWD/armv7-work}" && pwd)
JOBS=${JOBS:-$(nproc)}
ARM_IMAGE=${ARM_IMAGE:-node:22-bookworm}
GLIBC_IMAGE=${GLIBC_IMAGE:-arm32v7/debian:trixie}
QEMU=${QEMU:-qemu-arm-static}
NODE_RELEASE_REPO=${NODE_RELEASE_REPO:-maurerr/node-26}
if [ -z "${NODE_VERSION:-}" ]; then
  # Newest published release in the Node 26 repo, e.g. v26.15.1-armv7 -> 26.15.1.
  NODE_VERSION=$(curl -fsSL -o /dev/null -w '%{url_effective}' \
    "https://github.com/${NODE_RELEASE_REPO}/releases/latest")
  NODE_VERSION=${NODE_VERSION##*/}
  NODE_VERSION=${NODE_VERSION%-armv7}
fi
NODE_VERSION=${NODE_VERSION#v}
NAME=opencode-server-armv7
OUT="$WORK/$NAME"
ARM_CFLAGS="-march=armv7-a -mfpu=vfpv3-d16 -mfloat-abi=hard"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Fails when an ARM ELF file needs VFPv4; NEON is allowed for the Node armv7l runtime.
check_baseline() {
  local attrs
  attrs=$(readelf -A "$1")
  printf '%s: %s\n' "$(basename "$1")" "$(grep -E 'Tag_FP_arch|Tag_Advanced_SIMD' <<<"$attrs" | xargs)"
  if grep -q 'VFPv4' <<<"$attrs"; then die "$1 needs VFPv4"; fi
}

# Fails unless the file is a 32-bit ARM ELF within the baseline above; guards the asset swaps in assemble
# against silently shipping the bundle's x64 binaries.
check_arm() {
  readelf -h "$1" | grep -q 'Machine:.*ARM' || die "$1 is not an ARM ELF"
  check_baseline "$1"
}

stage_node_bundle() {
  log "Node bundle ($TAG)"
  (cd "$SRC" && bun install)
  # --skip-web-ui: the browser UI needs the Rust web build; this bundle serves the API and the TUI.
  (cd "$SRC" && OPENCODE_CHANNEL=latest OPENCODE_VERSION="$VERSION" \
    bun run --cwd packages/cli script/build-node.ts --bundle-only --skip-install --skip-web-ui)
  test -f "$SRC/packages/cli/dist-node/opencode.mjs"
}

stage_client() {
  log "Rust client ($NATIVE_VERSION)"
  : "${OPENTUI_LIB_DIR:?OPENTUI_LIB_DIR must name the armv7 OpenTUI library directory}"
  local cli="$NATIVE_SRC/packages/cli-rs"
  (cd "$cli" && cargo fetch)
  # opentui-sys accepts only the targets OpenTUI releases for; build a patched copy that knows armv7.
  local crate
  crate=$(cd "$cli" && cargo metadata --format-version 1 | python3 -c '
import json, sys, os
pkgs = json.load(sys.stdin)["packages"]
print(os.path.dirname(next(p["manifest_path"] for p in pkgs if p["name"] == "opentui-sys")))')
  rm -rf "$WORK/opentui-sys"
  cp -a "$crate" "$WORK/opentui-sys"
  chmod -R u+w "$WORK/opentui-sys"
  python3 "$here/patch-opentui-sys.py" "$WORK/opentui-sys/build.rs"
  if ! grep -q 'opentui-sys = { path = "'"$WORK/opentui-sys"'" }' "$cli/Cargo.toml"; then
    grep -q '^\[patch.crates-io\]' "$cli/Cargo.toml" && die "$cli/Cargo.toml already has a [patch.crates-io] section"
    printf '\n[patch.crates-io]\nopentui-sys = { path = "%s" }\n' "$WORK/opentui-sys" >> "$cli/Cargo.toml"
  fi
  (cd "$cli" && OPENTUI_LIB_DIR="$OPENTUI_LIB_DIR" OPENCODE_VERSION="$NATIVE_VERSION" \
    CARGO_PROFILE_RELEASE_DEBUG=false CARGO_PROFILE_RELEASE_STRIP=symbols \
    CARGO_TARGET_DIR="$WORK/target" \
    cargo zigbuild --release --target armv7-unknown-linux-musleabihf --bin opencode-native -j "$JOBS")
  cp "$WORK/target/armv7-unknown-linux-musleabihf/release/opencode-native" "$WORK/opencode-native"
  check_baseline "$WORK/opencode-native"
}

stage_addons() {
  log "ARM native modules ($ARM_IMAGE) and glibc runtime ($GLIBC_IMAGE)"
  local watcher
  watcher=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["dependencies"]["@parcel/watcher"])' \
    "$SRC/packages/cli/package.json")
  rm -rf "$WORK/arm" && mkdir -p "$WORK/arm"
  # Pass any proxy from the host environment through (unset on CI runners).
  local -a proxy_args=()
  local v
  for v in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
    [ -n "${!v:-}" ] && proxy_args+=(-e "$v=${!v}")
  done
  docker run --rm --platform linux/arm/v7 -v "$WORK/arm:/out" \
    -e WATCHER="$watcher" -e JOBS="$JOBS" -e CFLAGS="$ARM_CFLAGS" -e CXXFLAGS="$ARM_CFLAGS" \
    -e npm_config_jobs="$JOBS" -e OWNER="$(id -u):$(id -g)" \
    -e npm_config_target="$NODE_VERSION" -e npm_config_disturl=https://nodejs.org/download/release \
    "${proxy_args[@]}" \
    "$ARM_IMAGE" bash -euo pipefail -c '
      command -v g++ >/dev/null || { apt-get update -qq && apt-get install -y -qq python3 make g++ >/dev/null; }
      # The server loads node-pty through the @lydell/node-pty API, which ships no armv7 build; node-pty has the
      # same API and compiles from source. Both addons are built against the Node 26 headers (npm_config_target),
      # regardless of the container Node version.
      mkdir -p /tmp/pty && cd /tmp/pty && npm init -y >/dev/null
      npm install --no-audit --no-fund --build-from-source node-pty@1.0.0
      cp -a node_modules/node-pty /out/node-pty
      # The published @parcel/watcher armv7 build needs VFPv4, which Cortex-A9 lacks.
      cd /tmp && npm pack --silent "@parcel/watcher@$WATCHER" && tar xzf parcel-watcher-*.tgz && cd package
      npm install --ignore-scripts --omit=dev --omit=optional --no-audit --no-fund
      node "$(npm root -g)/npm/node_modules/node-gyp/bin/node-gyp.js" rebuild -j "$JOBS"
      cp build/Release/watcher.node /out/watcher.node
      chown -R "$OWNER" /out'
  # The bundled Node 26 is linked against trixie glibc (GLIBC_2.38+, GLIBCXX_3.4.32); donate that runtime here
  # instead of the addon image's older bookworm libraries. Addons built above only use older symbols, which the
  # newer glibc remains compatible with.
  docker run --rm --platform linux/arm/v7 -v "$WORK/arm:/out" -e OWNER="$(id -u):$(id -g)" \
    "$GLIBC_IMAGE" bash -euo pipefail -c '
      mkdir -p /out/glibc
      for lib in ld-linux-armhf.so.3 libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 libresolv.so.2 \
                 libnss_dns.so.2 libnss_files.so.2 libgcc_s.so.1 libstdc++.so.6 libatomic.so.1; do
        cp -L "/lib/arm-linux-gnueabihf/$lib" /out/glibc/ 2>/dev/null \
          || cp -L "/usr/lib/arm-linux-gnueabihf/$lib" /out/glibc/ 2>/dev/null || true
      done
      chown -R "$OWNER" /out'
  check_baseline "$WORK/arm/watcher.node"
  check_baseline "$WORK/arm/node-pty/build/Release/pty.node"
}

stage_node() {
  # Upstream ships no 32-bit ARM builds; the runtime comes from the maurerr/node-26 releases
  # (cross-built for ARMv7 hard-float/NEON). The release tarball carries ./usr/local/bin/node.
  local version="v$NODE_VERSION" file="node-v$NODE_VERSION-linux-armv7.tar.gz"
  log "Node $version runtime ($NODE_RELEASE_REPO release)"
  rm -rf "$WORK/node-dl" "$WORK/node" && mkdir -p "$WORK/node-dl"
  (
    cd "$WORK/node-dl"
    curl -fsSLO "https://github.com/${NODE_RELEASE_REPO}/releases/download/${version}-armv7/$file"
    curl -fsSLO "https://github.com/${NODE_RELEASE_REPO}/releases/download/${version}-armv7/$file.sha256"
    sha256sum -c "$file.sha256"
    tar xzf "$file"
  )
  mkdir -p "$WORK/node/bin"
  cp "$WORK/node-dl/usr/local/bin/node" "$WORK/node/bin/node"
  # The release tarball has no top-level LICENSE; take it from the matching Node tag.
  curl -fsSL "https://raw.githubusercontent.com/nodejs/node/$version/LICENSE" -o "$WORK/node/LICENSE"
  printf '%s\n' "$version" > "$WORK/node/VERSION"
  check_baseline "$WORK/node/bin/node"
}

stage_ripgrep() {
  log "ripgrep (armv7 musl, static)"
  local version name
  version=$(sed -n 's/^export const VERSION = "\([^"]*\)".*/\1/p' "$SRC/packages/core/src/ripgrep/release.ts")
  [ -n "$version" ] || die "could not read the ripgrep version"
  name="ripgrep-$version-armv7-unknown-linux-musleabihf"
  rm -rf "$WORK/rg-dl" && mkdir -p "$WORK/rg-dl" && cd "$WORK/rg-dl"
  curl -fsSLO "https://github.com/BurntSushi/ripgrep/releases/download/$version/$name.tar.gz"
  curl -fsSLO "https://github.com/BurntSushi/ripgrep/releases/download/$version/$name.tar.gz.sha256"
  sha256sum -c "$name.tar.gz.sha256"
  tar xzf "$name.tar.gz"
  cp "$name/rg" "$WORK/rg"
  check_baseline "$WORK/rg"
  cd - >/dev/null
}

stage_pty() {
  log "Persistent PTY helper (armv7 musl, static)"
  local daemon="$SRC/packages/process-daemon" zig_version=0.16.0 zig_dir
  # build.rs maps Rust targets to Zig targets for libghostty-vt and panics on ones it does not know;
  # upstream releases only x64/arm64, so teach the checkout armv7 (idempotent).
  if ! grep -q 'armv7-unknown-linux-musleabihf' "$daemon/build.rs"; then
    python3 - "$daemon/build.rs" <<'PY'
import sys
path = sys.argv[1]
source = open(path).read()
old = '"aarch64-unknown-linux-musl" => "aarch64-linux-musl",'
assert old in source, "build.rs target match changed shape"
source = source.replace(old, old + '\n            "armv7-unknown-linux-musleabihf" => "arm-linux-musleabihf",'
                                     '\n            "armv7-unknown-linux-gnueabihf" => "arm-linux-gnueabihf",')
open(path, "w").write(source)
PY
  fi
  # The pinned Ghostty revision builds with Zig 0.16; the workflow's Zig (for the client) is newer.
  zig_dir="$WORK/zig-$zig_version"
  if [ ! -x "$zig_dir/zig" ]; then
    [ "$(uname -m)" = x86_64 ] || die "stage pty downloads an x86_64 Zig; set up Zig $zig_version manually on $(uname -m)"
    rm -rf "$WORK/zig-dl" && mkdir -p "$WORK/zig-dl"
    (cd "$WORK/zig-dl" \
      && curl -fsSLO "https://ziglang.org/download/$zig_version/zig-x86_64-linux-$zig_version.tar.xz" \
      && tar xf "zig-x86_64-linux-$zig_version.tar.xz" \
      && mv "zig-x86_64-linux-$zig_version" "$zig_dir")
  fi
  # The checked-in bindgen bindings hardcode 64-bit layout asserts (size/align/offset - N). The
  # repr(C) layouts themselves use pointer/usize fields and are correct on 32-bit; only the assert
  # constants are not. Neutralize them in this checkout (expr - expr) for the armv7 build.
  if ! grep -q 'size_of::<GhosttyString>() - ::std' "$daemon/src/ghostty/ffi.rs"; then
    python3 - "$daemon/src/ghostty/ffi.rs" <<'PY'
import re, sys
path = sys.argv[1]
source = open(path).read()
pattern = r"(::std::mem::(?:size_of|align_of)::<[^>]+>\(\)|::std::mem::offset_of!\([^)]*\)) - \d+usize"
source, count = re.subn(pattern, r"\1 - \1", source)
assert count > 0, "no bindgen layout asserts found to patch"
open(path, "w").write(source)
print(f"patched {count} bindgen layout asserts for 32-bit")
PY
  fi
  # Zig's arm32 C ABI passes composite (struct) arguments 8-byte aligned: a struct that
  # would start in an odd register is moved to the stack instead. Rust/Clang pass an
  # align-4 struct starting in that register, so ghostty_formatter_terminal_new (options
  # after three pointers) read every field shifted by one word: emit became HTML and the
  # selection pointer became padding garbage, crashing the daemon on snapshot on hardware.
  # Marking the by-value option structs align(8) makes Rust pass them the way Zig expects;
  # sizes and field offsets are unchanged. Verified with a Rust->Zig replica under QEMU.
  if ! grep -q 'repr(C, align(8))' "$daemon/src/ghostty/ffi.rs"; then
    python3 - "$daemon/src/ghostty/ffi.rs" <<'PYEOF'
import sys
path = sys.argv[1]
source = open(path).read()
for name in ("GhosttyFormatterTerminalOptions",
             "GhosttyTerminalSelectionFormatOptions",
             "GhosttyTerminalOptions"):
    # replace only the repr directly above this struct
    idx = source.index("pub struct " + name)
    head = source.rindex("#[repr(C)]", 0, idx)
    source = source[:head] + "#[repr(C, align(8))]" + source[head + len("#[repr(C)]"):]
open(path, "w").write(source)
print("patched by-value option structs to align(8) for Zig arm32 ABI")
PYEOF
  fi
  # Pre-fetch Ghostty at the daemon's pinned revision (build.rs would fetch it into OUT_DIR itself)
  # so the simdutf PIC condition can be patched: it matches abi == .musl but not .musleabihf, so
  # armv7 hard-float builds simdutf without PIC and the linker rejects its R_ARM_ABS32 relocations.
  # build.rs only forbids changes under include/ghostty, so pkg/ patches keep the ABI pin intact.
  local ghostty_rev ghostty_dir
  ghostty_rev=$(cat "$daemon/ghostty-revision")
  ghostty_dir="$WORK/ghostty-$ghostty_rev"
  if [ ! -d "$ghostty_dir/.git" ]; then
    rm -rf "$ghostty_dir" && mkdir -p "$ghostty_dir"
    git -C "$ghostty_dir" init -q
    git -C "$ghostty_dir" fetch -q --depth=1 https://github.com/ghostty-org/ghostty.git "$ghostty_rev"
    git -C "$ghostty_dir" -c core.longpaths=true checkout -q --detach FETCH_HEAD
  fi
  if ! grep -q 'musleabihf' "$ghostty_dir/pkg/simdutf/build.zig"; then
    python3 - "$ghostty_dir/pkg/simdutf/build.zig" <<'PY'
import sys
path = sys.argv[1]
source = open(path).read()
old = "target.result.abi == .musl or"
assert old in source, "simdutf PIC condition changed shape"
source = source.replace(old, old + "\n        target.result.abi == .musleabihf or")
open(path, "w").write(source)
PY
  fi
  # The daemon pins its own Rust toolchain; make sure it has the armv7 std.
  (cd "$daemon" && rustup target add armv7-unknown-linux-musleabihf)
  (cd "$daemon" && PATH="$zig_dir:$PATH" OPENCODE_ZIG_CPU=cortex_a9 \
    GHOSTTY_SOURCE_DIR="$ghostty_dir" CARGO_TARGET_DIR="$WORK/target" \
    cargo zigbuild --locked --release --target armv7-unknown-linux-musleabihf -j "$JOBS")
  cp "$WORK/target/armv7-unknown-linux-musleabihf/release/opencode-pty" "$WORK/opencode-pty"
  chmod +x "$WORK/opencode-pty"
  check_arm "$WORK/opencode-pty"
}

stage_fff() {
  log "Fast file search (fff armv7 glibc + ffi-rs arm)"
  local fff_version ffi_version toolchain
  fff_version=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["devDependencies"]["@ff-labs/fff-bin-linux-x64-gnu"])' \
    "$SRC/packages/cli/package.json")
  ffi_version=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["devDependencies"]["@yuuang/ffi-rs-linux-x64-gnu"])' \
    "$SRC/packages/cli/package.json")
  log "fff v$fff_version, ffi-rs $ffi_version (versions pinned by packages/cli)"
  # libfff_c.so loads into the bundled glibc Node, so it must be gnueabihf, not musl. The default
  # (ripgrep) feature is the pure-Rust walker; upstream's zlob feature would need a Zig glob library.
  rm -rf "$WORK/fff-src"
  git clone --depth 1 --branch "v$fff_version" https://github.com/dmtrKovalenko/fff.git "$WORK/fff-src"
  # fff's rust-toolchain.toml asks for stable+extras; build with the workflow's default toolchain instead.
  toolchain=$(rustup default 2>/dev/null | awk '{print $1}')
  [ -n "$toolchain" ] && export RUSTUP_TOOLCHAIN="$toolchain"
  (cd "$WORK/fff-src" && rustup target add armv7-unknown-linux-gnueabihf)
  (cd "$WORK/fff-src" && CARGO_TARGET_DIR="$WORK/target" \
    cargo zigbuild --locked --profile ci -p fff-c --target armv7-unknown-linux-gnueabihf.2.28 -j "$JOBS")
  unset RUSTUP_TOOLCHAIN
  cp "$WORK/target/armv7-unknown-linux-gnueabihf/ci/libfff_c.so" "$WORK/libfff_c.so"
  check_arm "$WORK/libfff_c.so"
  # ffi-rs already publishes an armv7 hard-float build (VFPv3-D16, GLIBC <= 2.28); take it as-is.
  command -v npm >/dev/null || die "stage fff needs npm on the host to fetch @yuuang/ffi-rs-linux-arm-gnueabihf"
  rm -rf "$WORK/ffi-dl" && mkdir -p "$WORK/ffi-dl"
  (cd "$WORK/ffi-dl" \
    && npm pack --silent "@yuuang/ffi-rs-linux-arm-gnueabihf@$ffi_version" >/dev/null \
    && tar xzf yuuang-ffi-rs-linux-arm-gnueabihf-*.tgz)
  cp "$WORK/ffi-dl/package/ffi-rs.linux-arm-gnueabihf.node" "$WORK/ffi-rs.node"
  check_arm "$WORK/ffi-rs.node"
}

# The asset path the bundle's prelude sets an environment variable to; the bundle names the x64 package directories,
# so the ARM builds go in under those names.
asset_key() {
  python3 - "$1" "$2" <<'PY'
import re, sys
bundle, var = sys.argv[1], sys.argv[2]
m = re.search(r'process\.env\.' + var + r'=__ocPath\.join\(__ocAssetRoot,"([^"]+)"\)', open(bundle).read())
if not m:
    sys.exit(f"{var} not found in {bundle}")
print(m.group(1))
PY
}

stage_assemble() {
  log "Assemble $NAME"
  local dist="$SRC/packages/cli/dist-node" bundle
  bundle="$dist/opencode.mjs"
  rm -rf "$OUT"
  mkdir -p "$OUT/app" "$OUT/node/bin" "$OUT/node/glibc/lib"
  cp "$bundle" "$OUT/app/opencode.mjs"
  cp -a "$dist/assets" "$OUT/app/assets"

  local pty watcher rg fff ffi
  pty=$(asset_key "$bundle" OPENCODE_NODE_PTY_PATH)       # <package>/lib/index.js
  watcher=$(asset_key "$bundle" OPENCODE_PARCEL_WATCHER_PATH)
  rg=$(asset_key "$bundle" OPENCODE_RIPGREP_PATH)
  fff=$(asset_key "$bundle" FFF_BINARY_PATH)
  ffi=$(asset_key "$bundle" OPENCODE_FFF_FFI_PATH)
  pty=${pty%/lib/index.js}
  rm -rf "$OUT/app/assets/$pty"
  cp -a "$WORK/arm/node-pty" "$OUT/app/assets/$pty"
  mkdir -p "$(dirname "$OUT/app/assets/$watcher")" "$(dirname "$OUT/app/assets/$rg")" \
    "$(dirname "$OUT/app/assets/$fff")" "$(dirname "$OUT/app/assets/$ffi")" \
    "$OUT/app/assets/opencode-pty"
  cp "$WORK/arm/watcher.node" "$OUT/app/assets/$watcher"
  cp "$WORK/rg" "$OUT/app/assets/$rg"
  cp "$WORK/libfff_c.so" "$OUT/app/assets/$fff"
  cp "$WORK/ffi-rs.node" "$OUT/app/assets/$ffi"
  # The prelude sets OPENCODE_PTY_BIN to this fixed asset path when the user has not set it.
  cp "$WORK/opencode-pty" "$OUT/app/assets/opencode-pty/opencode-pty"
  chmod +x "$OUT/app/assets/opencode-pty/opencode-pty"
  check_arm "$OUT/app/assets/$fff"
  check_arm "$OUT/app/assets/$ffi"
  check_arm "$OUT/app/assets/opencode-pty/opencode-pty"

  cp "$WORK/node/bin/node" "$OUT/node/bin/node"
  cp "$WORK/node/LICENSE" "$OUT/node/LICENSE"
  cp "$WORK/node/VERSION" "$OUT/node/VERSION"
  cp "$WORK"/arm/glibc/* "$OUT/node/glibc/lib/"
  cp "$WORK/opencode-native" "$OUT/opencode-native"
  cp "$here/files/node-run" "$OUT/node/run"
  cp "$here/files/opencode" "$here/files/opencode-serve" "$here/files/launch.sh" "$OUT/"
  # The native client's updater requires the bundled server executable and this companion version file.
  printf '%s\n' "$VERSION" > "$OUT/opencode.version"
  sed -e "s/@VERSION@/$VERSION/g" -e "s/@NATIVE_VERSION@/$NATIVE_VERSION/g" \
    -e "s/@NODE@/$(cat "$WORK/node/VERSION")/g" "$here/files/README.txt" > "$OUT/README.txt"
  chmod +x "$OUT/node/run" "$OUT/opencode" "$OUT/opencode-serve" "$OUT/launch.sh" "$OUT/opencode-native" "$OUT/node/bin/node"
  (cd "$OUT" && find . -type f ! -name checksums.sha256 -print0 | sort -z | xargs -0 sha256sum > checksums.sha256)

  local archive="$WORK/opencode-$TAG-linux-armv7.tar.gz"
  tar -czf "$archive" -C "$WORK" "$NAME"
  (cd "$WORK" && sha256sum "$(basename "$archive")" > "$(basename "$archive").sha256")
  ls -lh "$archive"
}

stage_smoke() {
  log "Smoke test under $QEMU -cpu cortex-a9"
  # Let QEMU load Node's PT_INTERP from the bundled sysroot. Invoking ld-linux
  # as QEMU's main guest executable can trigger user-mode loader mapping faults.
  local qemu=("$QEMU" -cpu cortex-a9)
  local node=("${qemu[@]}" -L "$OUT/node/glibc" "$OUT/node/bin/node"
    --use-system-ca --disable-warning=ExperimentalWarning "$OUT/app/opencode.mjs")
  local got
  log "Check static Rust client"
  got=$("${qemu[@]}" "$OUT/opencode-native" --version)
  [ "$got" = "opencode-native v$NATIVE_VERSION" ] || die "opencode-native reports '$got', expected opencode-native v$NATIVE_VERSION"
  log "Check bundled Node runtime"
  got=$("${qemu[@]}" -L "$OUT/node/glibc" "$OUT/node/bin/node" --version)
  node_version=$(cat "$WORK/node/VERSION")
  [ "$got" = "$node_version" ] || die "bundled Node reports '$got', expected '$node_version'"
  log "Check persistent PTY helper"
  got=$("${qemu[@]}" "$OUT/app/assets/opencode-pty/opencode-pty" help)
  grep -q 'daemon' <<<"$got" || die "opencode-pty help does not mention daemon: $got"
  # Direct daemon exercise: create a terminal and snapshot it (the Ghostty formatter path).
  # Real hardware died on the first snapshot while help/creation worked, so cover it here.
  # The client spawns the daemon via current_exe; under QEMU that needs binfmt for the
  # re-exec, which the workflow registers. The shell child is the host /bin/sh.
  log "Check persistent PTY daemon snapshot (play)"
  local play_dir play_out
  play_dir=$(mktemp -d)
  play_out=$(printf 'new /bin/sh\nwait 1000\nrun echo play-smoke-marker\nwait 1000\nscreen\nquit\n' \
    | timeout 120 "${qemu[@]}" "$OUT/app/assets/opencode-pty/opencode-pty" \
        play --name smoke --runtime-dir "$play_dir" 2>&1) || {
    printf '%s\n' "$play_out"; die "opencode-pty play failed"; }
  printf '%s\n' "$play_out"
  grep -q 'play-smoke-marker' <<<"$play_out" || die "play snapshot does not show the marker"
  grep -q 'checkpoint .* bytes' <<<"$play_out" || die "play snapshot has no checkpoint"
  log "Check fast file search libraries load in the bundled Node"
  local ffi_node fff_lib
  ffi_node=$(find "$OUT/app/assets" -name 'ffi-rs.*.node' | head -1)
  fff_lib=$(find "$OUT/app/assets" -name 'libfff_c.so' | head -1)
  [ -n "$ffi_node" ] && [ -n "$fff_lib" ] || die "fff assets missing from the bundle"
  got=$("${qemu[@]}" -L "$OUT/node/glibc" "$OUT/node/bin/node" -e '
    const ffi = require(process.argv[1])
    ffi.open({ library: "fff_c", path: process.argv[2] })
    console.log("fff loaded")' "$ffi_node" "$fff_lib")
  [ "$got" = "fff loaded" ] || die "fff load check reports '$got'"

  local home port=47321 log="$WORK/smoke-server.log" pid url
  home=$(mktemp -d)
  log "Start OpenCode server"
  HOME="$home" OPENCODE_PASSWORD=smoke "${node[@]}" serve --hostname 127.0.0.1 --port "$port" > "$log" 2>&1 &
  pid=$!
  # shellcheck disable=SC2064 # stop this server however the function ends
  trap "kill $pid 2>/dev/null || true" EXIT
  for _ in $(seq 1 120); do
    grep -q 'listening' "$log" && break
    kill -0 "$pid" 2>/dev/null || { cat "$log"; die "the server exited"; }
    sleep 2
  done
  grep -q 'listening' "$log" || { cat "$log"; die "the server did not start"; }
  url="http://127.0.0.1:$port"
  got=$(curl -fsS -m 60 -u opencode:smoke "$url/api/info" | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')
  [ "$got" = "$VERSION" ] || die "/api/info reports '$got'"
  curl -fsS -m 60 -u opencode:smoke "$url/api/location?directory=$home" > /dev/null
  log "Check file search in a git project (fff backend)"
  local project="$home/project"
  mkdir -p "$project" && git -C "$project" init -q && touch "$project/needle-smoke.txt"
  got=
  for _ in $(seq 1 30); do
    got=$(curl -fsS -m 60 -u opencode:smoke "$url/api/fs/find?location%5Bdirectory%5D=$project&query=needle-smoke" || true)
    grep -q 'needle-smoke' <<<"$got" && break
    sleep 2
  done
  grep -q 'needle-smoke' <<<"$got" || { cat "$log"; die "file search did not find needle-smoke.txt: $got"; }
  # Persistent PTY through the API, mirroring the hardware failure: creation returned 200
  # but the first snapshot returned 503 "opencode-pty closed without response".
  log "Check persistent PTY terminal snapshot via API"
  local session_id pty_id code body="$WORK/smoke-pty.json"
  code=$(curl -sS -m 60 -u opencode:smoke -o "$body" -w '%{http_code}' -X POST \
    -H 'content-type: application/json' \
    -d "{\"location\":{\"directory\":\"$project\"}}" "$url/api/session")
  [ "$code" = 200 ] || { cat "$body" "$log"; die "session create returned HTTP $code"; }
  session_id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$body")
  code=$(curl -sS -m 60 -u opencode:smoke -o "$body" -w '%{http_code}' -X POST \
    -H 'content-type: application/json' \
    -d "{\"command\":\"/bin/sh\",\"args\":[\"-c\",\"printf pty-smoke-ready; sleep 60\"],\"cwd\":\"$project\",\"title\":\"smoke\",\"env\":{}}" \
    "$url/api/experimental/session/$session_id/terminal")
  [ "$code" = 200 ] || { cat "$body" "$log"; die "terminal create returned HTTP $code"; }
  pty_id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$body")
  got=
  for _ in $(seq 1 15); do
    code=$(curl -sS -m 60 -u opencode:smoke -o "$body" -w '%{http_code}' \
      "$url/api/experimental/persistent-pty/$pty_id/snapshot" || echo 000)
    got=$(cat "$body" 2>/dev/null || true)
    [ "$code" = 200 ] && grep -q 'pty-smoke-ready' <<<"$got" && break
    sleep 2
  done
  [ "$code" = 200 ] || { cat "$log"; die "terminal snapshot returned HTTP $code: $got"; }
  grep -q 'pty-smoke-ready' <<<"$got" || { cat "$log"; die "terminal snapshot lacks marker: $got"; }
  python3 - "$body" <<'PYEOF' || { cat "$log"; die "terminal snapshot checkpoint empty/invalid"; }
import base64, json, sys
data = json.load(open(sys.argv[1]))["data"]
assert "pty-smoke-ready" in data["text"], data["text"]
assert "<style>" not in data["text"], data["text"][:200]
checkpoint = base64.b64decode(data["checkpoint"])
assert len(checkpoint) > 0
assert b"<style>" not in checkpoint, checkpoint[:200]
print("snapshot ok: cursor", data["cursor"])
PYEOF
  code=$(curl -sS -m 60 -u opencode:smoke -o "$body" -w '%{http_code}' -X DELETE \
    "$url/api/experimental/persistent-pty/$pty_id" || echo 000)
  case $code in 200|204) ;; *) cat "$body" "$log"; die "terminal delete returned HTTP $code" ;; esac
  # Direct daemon protocol test: snapshot + read_rows (the API read endpoint only
  # serves the most recently controlled terminal, so it cannot cover read_rows here).
  # Also captures daemon stderr, which the server-spawned daemon discards.
  log "Check persistent PTY daemon snapshot and read_rows (protocol)"
  local daemon_dir daemon_log="$WORK/smoke-daemon.log" daemon_pid
  daemon_dir=$(mktemp -d)
  "${qemu[@]}" "$OUT/app/assets/opencode-pty/opencode-pty" \
    daemon --name smoke --runtime-dir "$daemon_dir" > "$daemon_log" 2>&1 &
  daemon_pid=$!
  python3 - "$daemon_dir/smoke/service.json" <<'PYEOF' || { cat "$daemon_log"; kill "$daemon_pid" 2>/dev/null || true; die "daemon protocol snapshot/read_rows check failed"; }
import base64, json, os, socket, struct, sys, time
reg = None
for _ in range(100):
    if os.path.exists(sys.argv[1]):
        try:
            reg = json.load(open(sys.argv[1])); break
        except Exception:
            pass
    time.sleep(0.1)
assert reg, "daemon did not register"
def send(sock, request):
    payload = json.dumps({"token": reg["token"], "request": request}).encode()
    sock.sendall(struct.pack(">I", len(payload)) + payload)
def recv(sock):
    hdr = b""
    while len(hdr) < 4:
        chunk = sock.recv(4 - len(hdr))
        assert chunk, "daemon closed without response"
        hdr += chunk
    (length,) = struct.unpack(">I", hdr)
    data = b""
    while len(data) < length:
        chunk = sock.recv(length - len(data))
        assert chunk, "daemon closed mid-frame"
        data += chunk
    return json.loads(data)
def oneshot(request):
    sock = socket.socket(socket.AF_UNIX); sock.settimeout(30)
    sock.connect(reg["socket"]); send(sock, request)
    response = recv(sock); sock.close(); return response
own = socket.socket(socket.AF_UNIX); own.settimeout(30); own.connect(reg["socket"])
send(own, {"op": "own", "instance_id": reg["instance_id"], "ticket": None})
assert recv(own)["type"] == "owned"
created = oneshot({"op": "create_pty", "program": "/bin/sh",
                   "args": ["-c", "printf daemon-smoke-ready; sleep 60"],
                   "cwd": "/tmp", "env": {}, "group_id": "smoke",
                   "title": "smoke", "cols": 80, "rows": 24})
tid = created["process"]["id"]
snap = None
for _ in range(15):
    snap = oneshot({"op": "snapshot", "id": tid})
    if snap.get("type") == "snapshot" and "daemon-smoke-ready" in snap["text"]:
        break
    time.sleep(1)
assert snap and snap["type"] == "snapshot", snap
assert "daemon-smoke-ready" in snap["text"], snap["text"]
assert "<style>" not in snap["text"], snap["text"][:200]
checkpoint = base64.b64decode(snap["checkpoint_base64"])
assert checkpoint and b"<style>" not in checkpoint, checkpoint[:200]
rows = oneshot({"op": "read_rows", "id": tid, "rows": 24})
assert rows["type"] == "rows", rows
assert any("daemon-smoke-ready" in line for line in rows["lines"]), rows["lines"]
assert not any("<div" in line for line in rows["lines"]), rows["lines"]
assert oneshot({"op": "terminate", "id": tid})["type"] == "ok"
assert oneshot({"op": "shutdown"})["type"] == "ok"
print("daemon protocol ok: snapshot + read_rows plain text")
PYEOF
  wait "$daemon_pid" 2>/dev/null || { cat "$daemon_log"; die "daemon exited nonzero"; }
  # Managed-service persistence across client relaunch (hardware report: second TUI
  # launch created a new PTY service instead of reusing the terminal). Start the
  # background service through the native client exactly as launch.sh does, create
  # a terminal, then run the client again: discovery must reuse the same service
  # (same registration pid/url) and the terminal must still list + snapshot.
  log "Check managed service terminal persistence across client relaunch"
  local svc_home svc_url svc_url2 svc_reg svc_pid svc_pid2
  svc_home=$(mktemp -d)
  svc_url=$(HOME="$svc_home" OPENCODE_TS_BIN="$OUT/opencode" timeout 180 "${qemu[@]}" "$OUT/opencode-native" service start) || die "native client service start failed"
  svc_url=$(printf '%s' "$svc_url" | tail -1)
  log "managed service at $svc_url"
  svc_reg=$(find "$svc_home" -name 'service*.json' | head -1)
  [ -n "$svc_reg" ] || die "no service registration under $svc_home"
  svc_pid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$svc_reg")
  python3 - "$svc_reg" "$project" <<'PYEOF2' || die "managed service terminal create/snapshot failed"
import base64, json, sys, time, urllib.request
reg = json.load(open(sys.argv[1])); project = sys.argv[2]
auth = base64.b64encode(f"opencode:{reg.get('password','')}".encode()).decode()
def call(method, path, body=None):
    req = urllib.request.Request(reg["url"] + path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"authorization": f"Basic {auth}", "content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)
session = call("POST", "/api/session", {"location": {"directory": project}})["data"]["id"]
term = call("POST", f"/api/experimental/session/{session}/terminal",
    {"command": "/bin/sh", "args": ["-c", "printf persist-smoke-ready; sleep 300"],
     "cwd": project, "title": "persist-smoke", "env": {}})["data"]
open("/tmp/persist-smoke-ids.json", "w").write(json.dumps({"session": session, "pty": term["id"]}))
for _ in range(30):
    snap = call("GET", f"/api/experimental/persistent-pty/{term['id']}/snapshot")["data"]
    if "persist-smoke-ready" in snap["text"]:
        break
    time.sleep(2)
assert "persist-smoke-ready" in snap["text"], snap["text"]
print(f"managed terminal created session={session} pty={term['id']}")
PYEOF2
  # Second client launch: status + start must discover/reuse, not replace.
  HOME="$svc_home" OPENCODE_TS_BIN="$OUT/opencode" timeout 120 "${qemu[@]}" "$OUT/opencode-native" service status
  svc_url2=$(HOME="$svc_home" OPENCODE_TS_BIN="$OUT/opencode" timeout 180 "${qemu[@]}" "$OUT/opencode-native" service start) || die "second native client service start failed"
  svc_url2=$(printf '%s' "$svc_url2" | tail -1)
  svc_pid2=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$svc_reg")
  log "second launch service $svc_url2 pid $svc_pid2 (first $svc_url pid $svc_pid)"
  [ "$svc_url2" = "$svc_url" ] && [ "$svc_pid2" = "$svc_pid" ] || die "second client launch replaced the managed service"
  python3 - "$svc_reg" <<'PYEOF2' || die "terminal did not survive client relaunch"
import base64, json, sys, urllib.request
reg = json.load(open(sys.argv[1]))
ids = json.load(open("/tmp/persist-smoke-ids.json"))
auth = base64.b64encode(f"opencode:{reg.get('password','')}".encode()).decode()
def call(method, path):
    req = urllib.request.Request(reg["url"] + path, method=method,
        headers={"authorization": f"Basic {auth}"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)
terms = call("GET", f"/api/experimental/session/{ids['session']}/terminal")["data"]
assert any(t["id"] == ids["pty"] for t in terms), terms
snap = call("GET", f"/api/experimental/persistent-pty/{ids['pty']}/snapshot")["data"]
assert "persist-smoke-ready" in snap["text"], snap["text"]
print("terminal survived client relaunch: list + snapshot ok")
PYEOF2
  # Document service restart behavior (upstream stop is Pty::Clear): print, do not assert.
  HOME="$svc_home" OPENCODE_TS_BIN="$OUT/opencode" timeout 180 "${qemu[@]}" "$OUT/opencode-native" service restart || true
  svc_reg=$(find "$svc_home" -name 'service*.json' | head -1)
  python3 - "$svc_reg" <<'PYEOF2' || true
import base64, json, sys, urllib.request
reg = json.load(open(sys.argv[1]))
ids = json.load(open("/tmp/persist-smoke-ids.json"))
auth = base64.b64encode(f"opencode:{reg.get('password','')}".encode()).decode()
req = urllib.request.Request(reg["url"] + f"/api/experimental/session/{ids['session']}/terminal",
    headers={"authorization": f"Basic {auth}"})
try:
    terms = json.load(urllib.request.urlopen(req, timeout=60))["data"]
    print(f"after service restart: terminals={len(terms)} same_pty={any(t['id']==ids['pty'] for t in terms)}")
except Exception as e:
    print(f"after service restart: list failed: {e}")
PYEOF2
  HOME="$svc_home" OPENCODE_TS_BIN="$OUT/opencode" timeout 120 "${qemu[@]}" "$OUT/opencode-native" service stop || true

  # Handoff adoption: server A prepares a PTY handoff, exits, server B starts
  # with OPENCODE_PTY_HANDOFF and must adopt the same daemon/terminal. This is
  # the version-replace / in-app restart path (service stop/restart do NOT hand
  # off upstream and intentionally drop terminals).
  log "Check PTY handoff adoption across server restart"
  local ho_home ho_port=47322 ho_log="$WORK/smoke-handoff.log" ho_pid ho_url="http://127.0.0.1:47322" ho_json
  ho_home=$(mktemp -d)
  HOME="$ho_home" OPENCODE_PASSWORD=smoke "${node[@]}" serve --hostname 127.0.0.1 --port "$ho_port" > "$ho_log" 2>&1 &
  ho_pid=$!
  for _ in $(seq 1 60); do
    grep -q 'listening' "$ho_log" 2>/dev/null && break
    kill -0 "$ho_pid" 2>/dev/null || break
    sleep 2
  done
  grep -q 'listening' "$ho_log" || { cat "$ho_log"; die "handoff server A did not start"; }
  ho_json=$(python3 - "$ho_url" "$project" <<'PYEOF2'
import base64, json, sys, time, urllib.request
url, project = sys.argv[1], sys.argv[2]
auth = base64.b64encode(b"opencode:smoke").decode()
def call(method, path, body=None):
    req = urllib.request.Request(url + path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"authorization": f"Basic {auth}", "content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)
session = call("POST", "/api/session", {"location": {"directory": project}})["data"]["id"]
term = call("POST", f"/api/experimental/session/{session}/terminal",
    {"command": "/bin/sh", "args": ["-c", "printf handoff-smoke-ready; sleep 300"],
     "cwd": project, "title": "handoff-smoke", "env": {}})["data"]
for _ in range(30):
    snap = call("GET", f"/api/experimental/persistent-pty/{term['id']}/snapshot")["data"]
    if "handoff-smoke-ready" in snap["text"]:
        break
    time.sleep(2)
assert "handoff-smoke-ready" in snap["text"], snap["text"]
resp = call("POST", "/api/experimental/persistent-pty/handoff", {})
handoff = resp.get("data", resp)["handoff"]
assert handoff, "no handoff prepared"
print(json.dumps({"session": session, "pty": term["id"], "handoff": handoff}))
PYEOF2
  ) || { cat "$ho_log"; kill "$ho_pid" 2>/dev/null || true; die "handoff preparation failed"; }
  kill "$ho_pid" 2>/dev/null || true
  wait "$ho_pid" 2>/dev/null || true
  sleep 2
  HOME="$ho_home" OPENCODE_PASSWORD=smoke OPENCODE_PTY_HANDOFF=$(printf '%s' "$ho_json" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["handoff"]))') \
    "${node[@]}" serve --hostname 127.0.0.1 --port "$ho_port" >> "$ho_log" 2>&1 &
  ho_pid=$!
  for _ in $(seq 1 60); do curl -fsS -m 5 -u opencode:smoke "$ho_url/api/info" > /dev/null 2>&1 && break; sleep 2; done
  printf '%s' "$ho_json" > /tmp/handoff-smoke-ids.json
  python3 - "$ho_url" <<'PYEOF2' || { cat "$ho_log"; kill "$ho_pid" 2>/dev/null || true; die "handoff adoption failed"; }
import base64, json, sys, urllib.request
url = sys.argv[1]
ids = json.load(open("/tmp/handoff-smoke-ids.json"))
auth = base64.b64encode(b"opencode:smoke").decode()
def call(path):
    req = urllib.request.Request(url + path, headers={"authorization": f"Basic {auth}"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)
terms = call(f"/api/experimental/session/{ids['session']}/terminal")["data"]
assert any(t["id"] == ids["pty"] for t in terms), terms
snap = call(f"/api/experimental/persistent-pty/{ids['pty']}/snapshot")["data"]
assert "handoff-smoke-ready" in snap["text"], snap["text"]
print("handoff adoption ok: same terminal + snapshot after server restart")
PYEOF2
  kill "$ho_pid" 2>/dev/null || true
  wait "$ho_pid" 2>/dev/null || true

  log "Check native TUI client against the server"
  HOME="$home" OPENCODE_PASSWORD=smoke "${qemu[@]}" "$OUT/opencode-native" --server "$url" session list > /dev/null
  # The file watcher runs once the server has subscribed; it must still be alive.
  sleep 5
  kill -0 "$pid" 2>/dev/null || { cat "$log"; die "the server died after startup"; }
  echo "smoke test passed: server $TAG, native client $NATIVE_VERSION"
}

[ $# -gt 0 ] || set -- all
for stage in "$@"; do
  case $stage in
    all) for s in node-bundle client addons node ripgrep pty fff assemble smoke; do "$0" "$s"; done ;;
    node-bundle) stage_node_bundle ;;
    client) stage_client ;;
    addons) stage_addons ;;
    node) stage_node ;;
    ripgrep) stage_ripgrep ;;
    pty) stage_pty ;;
    fff) stage_fff ;;
    assemble) stage_assemble ;;
    smoke) stage_smoke ;;
    *) die "unknown stage: $stage" ;;
  esac
done
