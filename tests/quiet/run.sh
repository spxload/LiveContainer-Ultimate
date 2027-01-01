#!/bin/bash
# Run from the patched checkout. Framework calls are in-memory doubles.
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd)
U=LiveContainer/LiveContainerSwiftUI
B=$(mktemp -d)
trap 'rm -rf "$B"' EXIT
swiftc -frontend -parse -target arm64-apple-ios15.0 "$U/Utilities/LCProfileCheck.swift" "$U/Utilities/LCRPCheck.swift" "$U/Utilities/LCQuietTrial.swift" "$U/Utilities/LCConditionReport.swift" "$U/App/AppDelegate.swift" "$U/Views/Settings/LCPerformanceJITCenterView.swift"
swiftc -swift-version 5 "$U/Utilities/LCRPCheck.swift" "$U/Utilities/LCQuietPolicy.swift" "$D/PolicyTests.swift" -o "$B/policy"
"$B/policy"
python3 - "$U/Utilities/LCQuietTrial.swift" "$B/MainMock.swift" "$D" <<'PY'
import sys,pathlib
f,out,d=map(pathlib.Path,sys.argv[1:])
s=f.read_text()
s=s[s.index('@MainActor'):s.index('#endif')]
s=s.replace('Bundle.main','MockBundle.main').replace('Bundle(url:', 'MockBundle(url:').replace('UserDefaults.standard','Fixture.defaults')
s=s.replace('Self.interfaces()', 'Fixture.snapshot')
s=s.replace('Self.hasWiFiAndTunnel()', 'Fixture.network')
m=(d/'Mock.swift').read_text()
if sys.platform=='darwin':m=m.replace('import Glibc','import Darwin')
out.write_text(m+s+(d/'WakeTests.swift').read_text())
PY
swiftc -swift-version 5 "$U/Utilities/LCRPCheck.swift" "$U/Utilities/LCQuietPolicy.swift" "$U/Utilities/LCConditionReport.swift" "$B/MainMock.swift" -o "$B/wake"
for mode in locked noExtension noPair network echo noEcho expired stopped duplicate;do "$B/wake" "$mode";done
swiftc -swift-version 5 "$U/Utilities/LCRPCheck.swift" "$U/Utilities/LCQuietPolicy.swift" "$D/GuestTests.swift" -o "$B/guest"
"$B/guest"
python3 - "$B/MainMock.swift" "$D" <<'PYEND'
import pathlib,sys
p=pathlib.Path(sys.argv[1]);s=p.read_text()
p.write_text(s[:s.index("@main enum WakeTests")]+(pathlib.Path(sys.argv[2])/'GuestWake.swift').read_text())
PYEND
swiftc -swift-version 5 "$U/Utilities/LCRPCheck.swift" "$U/Utilities/LCQuietPolicy.swift" "$U/Utilities/LCConditionReport.swift" "$B/MainMock.swift" -o "$B/integrated"
for mode in session noGuest silent noRead noWrite early expiredDate noService noLab foreground interrupt revoke;do "$B/integrated" "$mode";done
if [[ $(uname -s) == Linux ]]; then
    sed -e '/^#if os(iOS)/,$d' "$U/Utilities/LCRPCheck.swift" > "$B/Discovery.swift"
    sed -n '/^@MainActor/,$p' "$U/Utilities/LCRPCheck.swift" | sed -e '/^#endif/d' -e 's/LCRPOwnService.wifiAddress()/MockOwn.wifiAddress()/g' -e 's/LCRPOwnService.run(/MockOwn.run(/g' >> "$B/Discovery.swift"
    cat "$D/BonjourMock.swift" >> "$B/Discovery.swift"
    swiftc -parse-as-library -swift-version 5 "$B/Discovery.swift" -o "$B/discovery"
    "$B/discovery"
fi
if [[ ${SKIP_SOCKETPAIR:-0} != 1 ]]; then
    swiftc -swift-version 5 "$U/Utilities/LCRPCheck.swift" "$D/RPTests.swift" -o "$B/frames"
    "$B/frames"
fi
python3 - "$B/MainMock.swift" "$D" <<'PYTEST'
import pathlib,sys
p=pathlib.Path(sys.argv[1])
s=p.read_text()
p.write_text(s[:s.index("@main enum GuestWake")]+(pathlib.Path(sys.argv[2])/'ConditionTests.swift').read_text())
PYTEST
swiftc -swift-version 5 "$U/Utilities/LCRPCheck.swift" "$U/Utilities/LCQuietPolicy.swift" "$U/Utilities/LCConditionReport.swift" "$B/MainMock.swift" -o "$B/conditions"
"$B/conditions"
