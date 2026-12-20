#!/usr/bin/env python3
"""Print the licenses of everything bundled into the app: each dylib in
Contents/Frameworks (traced back to its Homebrew formula), the Swift packages,
adb (the NOTICE.txt of its platform-tools, from $ADB_NOTICE) and the scrcpy server.

Usage: collect-licenses.py <path/to/App.app>  > ThirdPartyLicenses.txt
"""
import glob
import json
import os
import subprocess
import sys

LICENSE_NAMES = ("LICENSE", "LICENCE", "COPYING", "NOTICE", "COPYRIGHT", "AUTHORS")


def brew_prefix():
    try:
        return subprocess.run(["brew", "--prefix"], check=True, capture_output=True, text=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return "/opt/homebrew"


def formula_of(dylib, prefix):
    """The Cellar keg that installed a library with this file name."""
    name = os.path.basename(dylib)
    for path in glob.glob(os.path.join(prefix, "opt", "*", "lib", name)):
        real = os.path.realpath(path)
        parts = real.split(os.sep)
        if "Cellar" in parts:
            i = parts.index("Cellar")
            return parts[i + 1], os.sep.join(parts[: i + 3])
    return None, None


def license_files(folder):
    found = []
    for entry in sorted(os.listdir(folder)):
        path = os.path.join(folder, entry)
        if os.path.isfile(path) and entry.upper().startswith(LICENSE_NAMES):
            found.append(path)
    return found


def section(title, spdx, files):
    out = ["=" * 78, title + (f"  ({spdx})" if spdx else ""), "=" * 78, ""]
    for path in files:
        if len(files) > 1:
            out += [f"--- {os.path.basename(path)} ---", ""]
        with open(path, encoding="utf-8", errors="replace") as f:
            out.append(f.read().rstrip())
        out.append("")
    if not files:
        out += ["(No license file was installed with this package; see its SPDX identifier above.)", ""]
    return "\n".join(out)


def main():
    app = sys.argv[1]
    prefix = brew_prefix()
    kegs = {}
    for dylib in sorted(glob.glob(os.path.join(app, "Contents", "Frameworks", "*.dylib"))):
        formula, keg = formula_of(dylib, prefix)
        if formula:
            kegs.setdefault(formula, (keg, []))[1].append(os.path.basename(dylib))
        else:
            kegs.setdefault(os.path.basename(dylib), (None, [os.path.basename(dylib)]))

    spdx = {}
    names = [f for f, (keg, _) in kegs.items() if keg]
    if names:
        try:
            info = json.loads(subprocess.run(["brew", "info", "--json=v2", *names],
                                             check=True, capture_output=True, text=True).stdout)
            spdx = {f["name"]: f.get("license") or "" for f in info.get("formulae", [])}
        except (OSError, subprocess.CalledProcessError, ValueError):
            pass

    print("Third-party software in Dari")
    print("")
    print("Dari bundles the libraries below. Each is distributed under its own license,")
    print("reproduced here. Source code for each is available from its project and from")
    print("Homebrew (https://github.com/Homebrew/homebrew-core).")
    print("")
    for formula, (keg, libs) in sorted(kegs.items()):
        title = f"{formula} — {', '.join(libs)}"
        print(section(title, spdx.get(formula, ""), license_files(keg) if keg else []))

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    for name, spdx_id in (("SwiftTerm", "MIT"), ("CryptoSwift", "Zlib-style")):
        folder = os.path.join(root, ".build", "checkouts", name)
        files = license_files(folder) if os.path.isdir(folder) else []
        print(section(f"{name} (Swift package)", spdx_id, files[:1]))

    for version_file in sorted(glob.glob(os.path.join(app, "Contents", "Resources", "scrcpy-server-v*"))):
        name = os.path.basename(version_file)
        license_file = os.path.join(root, "vendor", "scrcpy", "LICENSE")
        files = [license_file] if os.path.isfile(license_file) else []
        print(section(f"scrcpy server — {name}, run on Android phones (https://github.com/Genymobile/scrcpy)",
                      "Apache-2.0", files))

    if os.path.isfile(os.path.join(app, "Contents", "Helpers", "adb")):
        notice = os.environ.get("ADB_NOTICE", "")
        files = [notice] if notice and os.path.isfile(notice) else []
        print(section("adb — Android SDK Platform-Tools (https://developer.android.com/tools/releases/platform-tools)",
                      "Apache-2.0 and others", files))


main()
