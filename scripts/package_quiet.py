"""Assemble a lab copy only. The normal package and its pinned component stay untouched."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
from zipfile import ZipFile, ZipInfo, ZIP_DEFLATED
from companions import TOOL_SHA, fetch
from ss_source_check import inspect

APP = "Payload/LiveContainer.app/"
SS = "Payload/SideStore.app/"
GUEST = APP + "Frameworks/SideStoreApp.framework/"
VERSION = "0.7.0-ultimate+6c257acf"
PIN = "ee63b31245d6edefdabb0c2fed4f881ebb8a54908f3308efaa9ac1a2ed988f4c"
ENTRY = b"runRoute:port:host:write:deadline:reply:"
CLIENT = b"quietRoute:port:host:write:deadline:reply:"
HOST = {
    "Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI": (b"LCQuietIPC", CLIENT),
    "Frameworks/SideStoreSupport.framework/SideStoreSupport": (CLIENT, ENTRY),
    "PlugIns/LiveProcess.appex/LiveProcess": (b"LC_QUIET_LIVEPROCESS_V1",),
}


def validate_host(z, lab=False):
    info = plistlib.loads(z.read(APP + "Info.plist"))
    if (info["CFBundleShortVersionString"] != "3.8.19" or
        bool(info.get("LCQuietLabV1")) != lab or
        "com.kdt.livecontainer.renewalcheck" not in info["BGTaskSchedulerPermittedIdentifiers"]):
        raise ValueError("Wrong host or background scheduler")
    for path, markers in HOST.items():
        data = z.read(APP + path)
        if not all(key in data for key in markers):
            raise ValueError("Missing quiet support in " + path)
    if not lab and hashlib.sha256(z.read(GUEST+"SideStore")).hexdigest() != PIN:
        raise ValueError("Unexpected original companion")
    return info


def check_guest(data):
    if b"LCQuietGuest" not in data or ENTRY not in data:
        raise ValueError("Guest does not have the dedicated renewal entry point")


def convert(binary, folder):
    tool, src, dest = (folder/name for name in ["dylibify","SideStore","SideStore.dylib"])
    fetch("https://github.com/LiveContainer/dylibify/releases/download/1.0/dylibify",tool,TOOL_SHA)
    tool.chmod(0o755)
    src.write_bytes(binary)
    subprocess.run([tool,src,dest],check=True)
    subprocess.run(["codesign","--force","--sign","-","--timestamp=none",dest],check=True)
    subprocess.run(["codesign","--verify",dest],check=True)
    return dest.read_bytes()


def assemble(host, guest, output, converter=convert):
    if output.exists():
        raise FileExistsError(output)
    if inspect(guest)["embedded"]:
        raise ValueError("Expected a standalone SideStore build")
    with ZipFile(host) as z, ZipFile(guest) as side:
        info = validate_host(z)
        source = plistlib.loads(side.read(SS+"Info.plist"))
        if source["CFBundleShortVersionString"] != VERSION:
            raise ValueError("Mismatched SideStore source")
        binary = side.read(SS+"SideStore")
        check_guest(binary)
        info["LCQuietLabV1"] = True
        info["CFBundleDisplayName"] = "LC Quiet Lab"
        info["LCVersionInfo"] = info["LCVersionInfo"]+" · Quiet Lab"
        output.parent.mkdir(parents=True,exist_ok=True)
        with tempfile.TemporaryDirectory(dir=output.parent) as work:
            tmp = Path(work)/"lab.ipa"
            converted = converter(binary,Path(work))
            check_guest(converted)
            with ZipFile(tmp,"w",ZIP_DEFLATED) as out:
                for item in z.infolist():
                    path = item.filename
                    if item.is_dir() or path.startswith(GUEST) and path != GUEST+"LCAppInfo.plist":
                        continue
                    data = plistlib.dumps(info,fmt=plistlib.FMT_BINARY) if path == APP+"Info.plist" else z.read(item)
                    out.writestr(item,data)
                for item in side.infolist():
                    if item.is_dir() or not item.filename.startswith(SS):
                        continue
                    name = item.filename[len(SS):]
                    if name.startswith(("PlugIns/","_CodeSignature/","Watch/")) or name in ("LCAppInfo.plist","embedded.mobileprovision"):
                        continue
                    if not name or '..' in Path(name).parts or Path(name).is_absolute():
                        raise ValueError(name)
                    entry = ZipInfo(GUEST+name)
                    entry.external_attr = (0o100755 << 16) if name=="SideStore" else item.external_attr
                    entry.compress_type = ZIP_DEFLATED
                    out.writestr(entry,converted if name=="SideStore" else side.read(item))
            with ZipFile(tmp) as result:
                validate_host(result,lab=True)
                check_guest(result.read(GUEST+"SideStore"))
                if len(result.namelist()) != len(set(result.namelist())) or result.testzip():
                    raise ValueError("Inconsistent archive")
                result.getinfo(GUEST+"LCAppInfo.plist")
                if any(n.startswith(GUEST+"PlugIns/") for n in result.namelist()):
                    raise ValueError("Nested app extension")
            if not inspect(tmp)["embedded"]:
                raise ValueError("Missing embedded SideStore")
            os.link(tmp,output)
    return hashlib.sha256(output.read_bytes()).hexdigest()


if __name__ == "__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("host",type=Path)
    parser.add_argument("guest",type=Path)
    args=parser.parse_args()
    dest=Path("dist/quiet-lab/Quiet-Lab.ipa")
    print(assemble(args.host,args.guest,dest),dest)
