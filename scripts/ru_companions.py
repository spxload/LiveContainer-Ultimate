"""Rebuild only the Russian resources for the two prebuilt companions before signing."""
import json
import plistlib
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SS = ROOT / "SideStorePatches" / "ru"
SD = ROOT / "StikDebugPatches" / "ru"
IB = SS / "InterfaceBuilder"
FORMAT = re.compile(r'%(?:\d+\$)?[- +#0]*\d*(?:\.\d+)?(?:ll|hh|[hlztL])?[@diuoxXfeEgGcsp%]')


def _read(path):
    entries = {}
    for number, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not raw.strip() or raw.startswith('/*'):
            continue
        match = re.fullmatch(r'(".*?") = (".*");', raw)
        if not match:
            raise ValueError(f"{path}:{number}: invalid string")
        key, value = map(json.loads, match.groups())
        if key in entries or not value.strip():
            raise ValueError(f"{path}:{number}: duplicate or blank")
        if FORMAT.findall(key) != FORMAT.findall(value):
            raise ValueError(f"{path}:{number}: changed placeholders in {key}")
        entries[key] = value
    return entries


def validate():
    """Validate tables and Interface Builder IDs even on hosts without Xcode."""
    resources = sorted([*IB.glob("*.storyboard"), *IB.glob("*.xib")])
    if len(resources) != 8:
        raise ValueError("Expected four SideStore storyboards and four XIBs")
    for src in resources:
        ids = {node.get('id') for node in ET.parse(src).iter()}
        for k in _read(SS / (src.stem + ".strings")):
            if k.split('.')[0] not in ids:
                raise ValueError(f"{src}: missing object {k}")
    for folder, count in ((SS, 1270), (SD, 408)):
        if len(_read(folder / "Localizable.strings")) < count:
            raise ValueError(f"{folder}: missing strings")
    return resources


def apply(target: Path):
    """Patch an extracted .app in the packaging staging directory on macOS."""
    sources = validate()
    side = target / "Frameworks/SideStoreApp.framework/ru.lproj"
    stik = target / "Frameworks/StikDebugApp.framework/ru.lproj"
    with tempfile.TemporaryDirectory() as folder:
        tmp = Path(folder)
        build = tmp / "ru.lproj"
        build.mkdir()
        for src in sources:
            translated = tmp / src.name
            strings = SS / (src.stem + ".strings")
            dst = build / (src.stem + (".storyboardc" if src.suffix == ".storyboard" else ".nib"))
            subprocess.run(["xcrun", "ibtool", "--strings-file", strings, "--write", translated, src], check=True)
            subprocess.run(["xcrun", "ibtool", "--compile", dst, "--module", "SideStore",
                            "--auto-activate-custom-fonts", "--target-device", "iphone",
                            "--target-device", "ipad", "--minimum-deployment-target", "15.0",
                            translated], check=True)
            if not dst.exists():
                raise ValueError(f"Missing compiled interface: {dst}")
        for source, destination in ((SS, side), (SD, stik)):
            table = destination / "Localizable.strings"
            # The companion release may also contain localized keys unknown to the host.
            previous = plistlib.loads(table.read_bytes())
            previous.update(_read(source / table.name))
            table.write_bytes(plistlib.dumps(previous, fmt=plistlib.FMT_BINARY))
        for src in build.iterdir():
            dst = side / src.name
            if dst.is_dir():
                shutil.rmtree(dst)
            elif dst.exists():
                dst.unlink()
            if src.is_dir():
                shutil.copytree(src, dst)
            else:
                shutil.copyfile(src, dst)


if __name__ == "__main__":
    print(f"Validated both Russian tables and {len(validate())} interfaces")
