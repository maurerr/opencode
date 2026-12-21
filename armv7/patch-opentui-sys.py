"""Teaches a copy of the opentui-sys crate's build script the armv7-unknown-linux-musleabihf target.

opentui-sys only accepts the targets OpenTUI publishes native libraries for. The armv7 library comes from the
mariusd84/opentui fork; its static archive does not carry libc++ (OpenTUI bundles it only into 64-bit archives), so
the program links Zig's libc++ and libc++abi.

Usage: patch-opentui-sys.py <path to opentui-sys/build.rs>
"""

import sys

path = sys.argv[1]
source = open(path).read()

if "armv7-unknown-linux-musleabihf" in source:
    sys.exit(0)

target_anchor = '    ("aarch64-unknown-linux-musl", "aarch64-linux-musl", "libopentui.so", "linux-arm64-musl"),\n'
target_line = '    ("armv7-unknown-linux-musleabihf", "arm-linux-musleabihf", "libopentui.so", "linux-armv7-musl"),\n'
link_anchor = '        } else if target.ends_with("-gnu") {\n'
link_block = (
    '        } else if target.starts_with("armv7-") {\n'
    '            for name in ["c++", "c++abi"] {\n'
    '                println!("cargo:rustc-link-lib={name}");\n'
    "            }\n"
)

for anchor in (target_anchor, link_anchor):
    if source.count(anchor) != 1:
        sys.exit(f"{path}: expected exactly one {anchor.strip()!r}; opentui-sys changed, update patch-opentui-sys.py")

source = source.replace(target_anchor, target_anchor + target_line, 1)
source = source.replace(link_anchor, link_block + link_anchor, 1)
open(path, "w").write(source)
