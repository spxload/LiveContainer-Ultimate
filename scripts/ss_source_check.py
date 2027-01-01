"""Compare a SideStore lab build to the components required by Ultimate."""
from pathlib import Path
from zipfile import ZipFile
import argparse
import json
import plistlib

MARKERS = {
    'login_preferences': 'LCLoginQuickApply',
    'login_recovery': '[LoginRecovery] Apple refused Anisette identity',
    'direct_rsd': 'CoreDeviceProxy and RSD handshake ready',
    'reuse_rsd': 'reusing healthy direct RSD connection',
    'install_recovery': 'retrying profile install once on a fresh heartbeat/tunnel',
    'refresh_cache': 'portal certificate serials once for this refresh group',
    'memory_ui': 'LCIRAMSection',
    'update_channel': '123huaiyy/LiveContainer-Ultimate/releases/download/',
}


def markers(content):
    return {k: v.encode() in content for k, v in MARKERS.items()}


def inspect(path):
    with ZipFile(path) as z:
        root = 'Payload/SideStore.app/'
        embedded = root + 'Info.plist' not in z.namelist()
        if embedded:
            root = 'Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/'
        info = plistlib.loads(z.read(root + 'Info.plist'))
        if info['CFBundleExecutable'] != 'SideStore':
            raise ValueError('Wrong app executable')
        version = info['CFBundleShortVersionString']
        if not version.startswith('0.7.0') or '6c257acf' not in version:
            raise ValueError('Wrong SideStore source version')
        for item in ['Intents.intentdefinition', 'ViewApp.intentdefinition',
                     'Metadata.appintents/extract.actionsdata','ru.lproj/Localizable.strings']:
            if not z.getinfo(root + item).file_size:
                raise ValueError('Missing ' + item)
        if not embedded:
            z.getinfo(root + 'PlugIns/AltWidgetExtension.appex/AltWidgetExtension')
        data = z.read(root + 'SideStore')
        return dict(version=version, embedded=embedded, markers=markers(data))


def source_tree(root):
    found = dict.fromkeys(MARKERS,False)
    for file in Path(root).rglob('*.swift'):
        if not all(found.values()):
            for key, present in markers(file.read_bytes()).items():
                found[key] |= present
    return found


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('ipa')
    parser.add_argument('--source')
    args = parser.parse_args()
    result = inspect(args.ipa)
    if args.source:
        result['visible_in_swift'] = source_tree(args.source)
    print(json.dumps(result, indent=2))
