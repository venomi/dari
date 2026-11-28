#!/usr/bin/env python3
"""Localization helper.

  scripts/localization.py keys            # write Localization/keys.json (every key in the code)
  scripts/localization.py check           # report missing and unused keys per language
  scripts/localization.py check --cached  # the same, against Localization/keys.json (no build)
  scripts/localization.py write ko t.json # write ko.lproj/Localizable.strings from {key: translation}

Keys come from the Swift compiler (-emit-localized-strings), so SwiftUI text,
String(localized:) and their interpolations (%@, %lld) match what the app looks up.
"""
import glob
import json
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LOC = os.path.join(ROOT, "Localization")


def extract_keys():
    work = tempfile.mkdtemp(prefix="dari-l10n-")
    out = os.path.join(work, "strings")
    os.makedirs(out)
    env = dict(os.environ, DEVELOPER_DIR=os.environ.get("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer"))
    subprocess.run(["swift", "build", "--build-path", os.path.join(work, "build"),
                    "-Xswiftc", "-emit-localized-strings",
                    "-Xswiftc", "-emit-localized-strings-path", "-Xswiftc", out],
                   cwd=ROOT, env=env, check=True, stdout=subprocess.DEVNULL)
    keys = {}
    source_root = os.path.join(ROOT, "Sources", "Dari") + os.sep
    for path in glob.glob(os.path.join(out, "*.stringsdata")):
        data = json.load(open(path))
        if not data["source"].startswith(source_root):
            continue
        rel = os.path.relpath(data["source"], ROOT)
        for entries in data["tables"].values():
            for e in entries:
                keys.setdefault(e["key"], f'{rel}:{e["location"]["startingLine"]}')
    return dict(sorted(keys.items()))


STRING_RE = re.compile(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)";', re.M)


def unescape(s):
    return s.encode("utf-8").decode("unicode_escape").encode("latin-1").decode("utf-8")


def read_strings(path):
    text = open(path, encoding="utf-8").read()
    return {unescape(k): unescape(v) for k, v in STRING_RE.findall(text)}


def placeholders(text):
    """Format specifiers, without positions: a translation may reorder them (%2$@)."""
    return [re.sub(r"\d\$", "", p) for p in re.findall(r"%(?:\d\$)?(?:ll|l)?[@dfsu]", text)]


def escape(s):
    return s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t")


def write_strings(lang, translations):
    folder = os.path.join(LOC, f"{lang}.lproj")
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, "Localizable.strings"), "w", encoding="utf-8") as f:
        f.write(f"/* Dari — {lang}. Keys are the English text; see scripts/localization.py. */\n\n")
        for key in sorted(translations):
            f.write(f'"{escape(key)}" = "{escape(translations[key])}";\n')


def main():
    command = sys.argv[1] if len(sys.argv) > 1 else "check"
    if command == "write":
        lang, source = sys.argv[2], sys.argv[3]
        write_strings(lang, json.load(open(source, encoding="utf-8")))
        print(f"wrote Localization/{lang}.lproj/Localizable.strings")
        return
    if "--cached" in sys.argv:
        keys = json.load(open(os.path.join(LOC, "keys.json"), encoding="utf-8"))
    else:
        keys = extract_keys()
    if command == "keys":
        os.makedirs(LOC, exist_ok=True)
        with open(os.path.join(LOC, "keys.json"), "w", encoding="utf-8") as f:
            json.dump(keys, f, ensure_ascii=False, indent=1)
        print(f"{len(keys)} keys written to Localization/keys.json")
        return
    status = 0
    print(f"{len(keys)} keys in the code")
    for path in sorted(glob.glob(os.path.join(LOC, "*.lproj", "Localizable.strings"))):
        lang = os.path.basename(os.path.dirname(path))[:-len(".lproj")]
        have = read_strings(path)
        missing = [k for k in keys if k not in have]
        unused = [k for k in have if k not in keys]
        bad = [k for k in keys if k in have and sorted(placeholders(k)) != sorted(placeholders(have[k]))]
        print(f"{lang:8} missing {len(missing):3}  unused {len(unused):3}  placeholder mismatch {len(bad):3}")
        for k in missing[:20] + bad[:20]:
            print(f"    {k!r}")
        if missing or bad:
            status = 1
    sys.exit(status)


main()
