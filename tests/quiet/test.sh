#!/bin/bash
# Use an isolated Linux checkout containing the SideStore overlay.
set -euo pipefail
q="$PWD/SideStorePatches/Quiet"
D=$(cd "$(dirname "$0")" && pwd)
B=$(mktemp -d)
cd "$B"
sed '/^import SideSign/d' "$q/QuietRenewal.swift" > Core.swift
swiftc -swift-version 5 "$D/Standins.swift" Core.swift "$D/Checks.swift" -o checks
./checks
sed -e '1d' -e '$d' -e '/^import \(UIKit\|SideSign\|Minimuxer\)/d' "$q/QuietDevice.swift" > Adapter.swift
swiftc -swift-version 5 "$D/Standins.swift" Core.swift Adapter.swift "$D/AdapterStandins.swift" -o adapter
./adapter
