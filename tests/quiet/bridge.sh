#!/bin/bash
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd)
B=$(mktemp -d)
trap 'rm -rf "$B"' EXIT
U=LiveContainer/LiveContainerSwiftUI/Utilities
export CARGO_PROFILE_DEV_DEBUG=0 CARGO_INCREMENTAL=0
cargo build --locked --manifest-path StikPairFFI/Cargo.toml
sed -e '1d' -e '$d' -e 's/import Darwin/import Glibc/' "$U/LCProfileCheck.swift" > "$B/Profile.swift"
swiftc -swift-version 5 -I StikPairFFI/include "$U/LCRPCheck.swift" "$B/Profile.swift" "$D/BridgeTests.swift" "${CARGO_TARGET_DIR:-StikPairFFI/target}/debug/libstikpair_ffi.a" -o "$B/test"
"$B/test" "$B"
