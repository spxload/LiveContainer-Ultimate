"""Prepare a public Quiet Lab prerelease from the checked combine artifact."""
import hashlib
from pathlib import Path
import re
import shutil
import sys
from zipfile import ZipFile

import package_quiet as lab


def prepare(commit: str, source: Path, dest: Path) -> None:
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise ValueError("Expected a full Git commit SHA")
    short = commit[:7]
    notes = Path("docs/quiet-updates.ru.md").read_text(encoding="utf-8")
    if not re.search(r"[А-Яа-яЁё]", notes) or "## Что изменилось" not in notes:
        raise ValueError("Add Russian release notes to docs/quiet-updates.ru.md")
    ipa = source / "Quiet-Lab.ipa"
    sha = hashlib.sha256(ipa.read_bytes()).hexdigest()
    if (source / "SHA256SUMS.txt").read_text().split() != [sha, ipa.name]:
        raise ValueError("IPA digest mismatch")
    with ZipFile(ipa) as app:
        info = lab.validate_host(app, lab=True)
        version, _, detail = info["LCVersionInfo"].partition(" ")
        if not re.fullmatch(r"\d+(?:\.\d+){2,3}", version) or "+" + short not in detail:
            raise ValueError("Wrong host revision")
        lab.check_guest(app.read(lab.GUEST + "SideStore"))
        if app.testzip() or len(set(app.namelist())) != len(app.namelist()):
            raise ValueError("Invalid archive")
        private = r"(?:\.p12|\.key|\.mobileprovision|\.mobiledevicepairing|\.p8|\.env|pairingfile[^/]*\.plist)$"
        if any(re.search(private, name, re.I) for name in app.namelist()):
            raise ValueError("Refusing to publish an archive with signing or pairing files")
    dest.mkdir(parents=True, exist_ok=False)
    override = Path("loopback-overrides/LC-EMProxy-Lab.stoverride")
    name = f"LiveContainer-{version}-RU-EMProxy-{short}.ipa"
    shutil.copyfile(ipa, dest / name)
    shutil.copyfile(override, dest / override.name)
    (dest / "SHA256SUMS.txt").write_text(
        f"{sha}  {name}\n{hashlib.sha256(override.read_bytes()).hexdigest()}  {override.name}\n"
    )
    print(f"tag=quiet-lab-{version}-{short}")
    print(f"title=LiveContainer Ultimate {version} RU · EMProxy · {short}")


if __name__ == "__main__":
    prepare(sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]))
