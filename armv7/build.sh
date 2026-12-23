#!/usr/bin/env bash
# Builds an ARMv7 bundle from two independent upstream revisions: the TypeScript server at TAG and the Rust
# opencode-native TUI client at NATIVE_VERSION. The Rust client is static musl; the server runs on the bundled
# Node 26 ARMv7 runtime from the maurerr/node-26 releases (upstream ships no 32-bit ARM builds). The Rust client
# and native addons target ARMv7-A/VFPv3-D16 without NEON. The Node 26 armv7 runtime also uses NEON, so the
# supported device baseline is ARMv7 hard-float + NEON (including the Turris Omnia Cortex-A9).
#
# Usage: build.sh <stage>...   stages: node-bundle client addons node ripgrep assemble smoke, or all
#
# Environment:
#   SRC              upstream OpenCode server checkout at TAG (required)
#   NATIVE_SRC       upstream opencode-native source checkout at its cli-rs tag (required)
#   TAG              upstream stable server tag, e.g. v2.6.7 (required)
#   NATIVE_VERSION   opencode-native source version, e.g. 0.1.0-preview.8 (required); the client reports TAG's version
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
  (cd "$cli" && OPENTUI_LIB_DIR="$OPENTUI_LIB_DIR" OPENCODE_VERSION="$VERSION" \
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

  local pty watcher rg
  pty=$(asset_key "$bundle" OPENCODE_NODE_PTY_PATH)       # <package>/lib/index.js
  watcher=$(asset_key "$bundle" OPENCODE_PARCEL_WATCHER_PATH)
  rg=$(asset_key "$bundle" OPENCODE_RIPGREP_PATH)
  pty=${pty%/lib/index.js}
  rm -rf "$OUT/app/assets/$pty"
  cp -a "$WORK/arm/node-pty" "$OUT/app/assets/$pty"
  mkdir -p "$(dirname "$OUT/app/assets/$watcher")" "$(dirname "$OUT/app/assets/$rg")"
  cp "$WORK/arm/watcher.node" "$OUT/app/assets/$watcher"
  cp "$WORK/rg" "$OUT/app/assets/$rg"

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
  [ "$got" = "opencode-native v$VERSION" ] || die "opencode-native reports '$got', expected opencode-native v$VERSION"
  log "Check bundled Node runtime"
  got=$("${qemu[@]}" -L "$OUT/node/glibc" "$OUT/node/bin/node" --version)
  node_version=$(cat "$WORK/node/VERSION")
  [ "$got" = "$node_version" ] || die "bundled Node reports '$got', expected '$node_version'"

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
    all) for s in node-bundle client addons node ripgrep assemble smoke; do "$0" "$s"; done ;;
    node-bundle) stage_node_bundle ;;
    client) stage_client ;;
    addons) stage_addons ;;
    node) stage_node ;;
    ripgrep) stage_ripgrep ;;
    assemble) stage_assemble ;;
    smoke) stage_smoke ;;
    *) die "unknown stage: $stage" ;;
  esac
done
