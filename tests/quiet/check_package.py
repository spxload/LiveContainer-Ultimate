import sys, tempfile, plistlib, hashlib
from pathlib import Path
from zipfile import ZipFile
sys.path.insert(0,"scripts")
import package_quiet as lab

with tempfile.TemporaryDirectory() as d:
    host,side,out=[Path(d)/x for x in ("host","ss","test.ipa")]
    old=b"test-pinned-companion"
    lab.PIN=hashlib.sha256(old).hexdigest()
    def package(flags=True):
        with ZipFile(host,"w") as z:
            for key,values in lab.HOST.items():
                z.writestr(lab.APP+key,b" ".join(values) if flags else b"_")
            z.writestr(lab.APP+"Info.plist",plistlib.dumps({"CFBundleShortVersionString":"3.8.19",
                "BGTaskSchedulerPermittedIdentifiers":["com.kdt.livecontainer.renewalcheck"],"LCVersionInfo":"test"}))
            z.writestr(lab.GUEST+"SideStore",old)
            z.writestr(lab.GUEST+"LCAppInfo.plist",b"guest")
            z.writestr(lab.APP+"PlugIns/LiveWidgetExtension.appex/Info.plist",b"widget")
    def guest(data):
        with ZipFile(side,"w") as z:
            z.writestr(lab.SS+"Info.plist",plistlib.dumps({"CFBundleExecutable":"SideStore","CFBundleShortVersionString":lab.VERSION}))
            z.writestr(lab.SS+"SideStore",data)
            for x in ["Intents.intentdefinition","ViewApp.intentdefinition","Metadata.appintents/extract.actionsdata",
                      "ru.lproj/Localizable.strings","PlugIns/AltWidgetExtension.appex/AltWidgetExtension"]:
                z.writestr(lab.SS+x,b"content")
    def run():lab.assemble(host,side,out,lambda b,_:b+"converted".encode())
    def reject(kind):
        try:run()
        except kind:return
        raise AssertionError("accepted invalid inputs")
    package(False);guest(b"LCQuietGuest "+lab.ENTRY);reject(ValueError)
    package();guest(b"standalone");reject(ValueError)
    guest(b"LCQuietGuest "+lab.ENTRY)
    original=host.read_bytes()
    run()
    assert original==host.read_bytes()
    with ZipFile(out) as z:
        assert z.read(lab.APP+"PlugIns/LiveWidgetExtension.appex/Info.plist")==b"widget"
        assert z.read(lab.GUEST+"SideStore").endswith(b"converted")
    reject(FileExistsError)
    print("PASS packaging with fixture binaries, missing components and overwrite refusal")
