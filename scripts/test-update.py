#!/usr/bin/env python3
"""Rehearse a signed update on temporary copies. No launch, keychain or permission requests."""
import fcntl
import subprocess
import sys
from pathlib import Path
from shutil import copytree
from tempfile import TemporaryDirectory

root = Path(__file__).resolve().parents[1]
if len(sys.argv) > 3:
    sys.exit("Usage: scripts/test-update.py [new-app [previous-app]]")
candidate = Path(sys.argv[1]) if len(sys.argv) >= 2 else root / "build/Skydive.app"
installed = Path(sys.argv[2]) if len(sys.argv) == 3 else Path("/Applications/Skydive.app")
with TemporaryDirectory(prefix="skydive-update-") as name:
    work = Path(name)
    old = copytree(installed, work / "current", symlinks=True)
    new = copytree(candidate, work / "candidate", symlinks=True)
    tool = work / "promote"
    subprocess.run(["xcrun", "swiftc", root / "scripts/promote.swift", "-o", tool], check=True)

    def promote(expected_error=None):
        result = subprocess.run([tool, "app", new, old], text=True, capture_output=True)
        if expected_error is None:
            result.check_returncode()
        elif not result.returncode or expected_error not in result.stderr:
            sys.exit("Expected update refusal: " + expected_error + "\n" + result.stderr)

    for app in (old, new):
        subprocess.run(["codesign", "--verify", "--deep", "--strict",
                        "-R=certificate leaf[subject.CN] exists", app], check=True)
    before, after = old.stat().st_ino, new.stat().st_ino
    with (old / "Contents/MacOS/Skydive").open("rb") as executable:
        fcntl.flock(executable, fcntl.LOCK_SH)
        promote("Quit Skydive")
    promote()
    if (old.stat().st_ino, new.stat().st_ino) != (after, before):
        sys.exit("The signed update did not swap the staged copies.")
    # Sign only the disposable old copy ad hoc. Its app ID stays identical.
    subprocess.run(["codesign", "--force", "--sign", "-", new], check=True)
    promote("Signing identity changed")
    if old.stat().st_ino != after:
        sys.exit("A failed update changed the installed test copy.")
    print("Signed update passed; running-app replacement and identity change both refused.")
