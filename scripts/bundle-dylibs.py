#!/usr/bin/env python3
"""Copy every non-system dylib an executable needs into <App>.app/Contents/Frameworks
and rewrite load commands so the app runs without Homebrew installed.

Usage: bundle-dylibs.py <path/to/App.app/Contents/MacOS/binary>
"""
import os
import shutil
import subprocess
import sys

SYSTEM_PREFIXES = ("/usr/lib/", "/System/")


def load_commands(path):
    out = subprocess.run(["otool", "-L", path], check=True, capture_output=True, text=True).stdout
    # First line is the file name; for dylibs the second line is its own install id.
    deps = [line.strip().split(" (")[0] for line in out.splitlines()[1:]]
    return deps


def rpaths(path):
    out = subprocess.run(["otool", "-l", path], check=True, capture_output=True, text=True).stdout
    lines = out.splitlines()
    result = []
    for i, line in enumerate(lines):
        if line.strip() == "cmd LC_RPATH":
            result.append(lines[i + 2].strip().split()[1])
    return result


def resolve(dep, owner):
    owner_dir = os.path.dirname(os.path.realpath(owner))
    if dep.startswith("@loader_path/"):
        return os.path.realpath(os.path.join(owner_dir, dep[len("@loader_path/"):]))
    if dep.startswith("@rpath/"):
        name = dep[len("@rpath/"):]
        for rp in rpaths(owner):
            base = rp.replace("@loader_path", owner_dir)
            candidate = os.path.join(base, name)
            if os.path.exists(candidate):
                return os.path.realpath(candidate)
        candidate = os.path.join(owner_dir, name)
        if os.path.exists(candidate):
            return os.path.realpath(candidate)
        return None
    if dep.startswith("@"):
        return None
    return os.path.realpath(dep) if os.path.exists(dep) else None


def main():
    binary = os.path.abspath(sys.argv[1])
    frameworks = os.path.join(os.path.dirname(os.path.dirname(binary)), "Frameworks")
    os.makedirs(frameworks, exist_ok=True)

    bundled = {}           # real source path -> bundled file name
    queue = [binary]
    fixups = []            # (file to patch, original load path, bundled name)

    while queue:
        current = queue.pop()
        source = current if current == binary else next(k for k, v in bundled.items()
                                                        if os.path.join(frameworks, v) == current)
        deps = load_commands(current)
        if current != binary:
            deps = deps[1:]   # skip the dylib's own id
        for dep in deps:
            if dep.startswith(SYSTEM_PREFIXES) or dep.startswith("@executable_path/../Frameworks/"):
                continue
            real = resolve(dep, source)
            if real is None:
                sys.exit(f"error: cannot resolve {dep} (needed by {source})")
            if real not in bundled:
                name = os.path.basename(dep)
                bundled[real] = name
                target = os.path.join(frameworks, name)
                shutil.copyfile(real, target)
                os.chmod(target, 0o755)
                queue.append(target)
            fixups.append((current, dep, bundled[real]))

    for path, dep, name in fixups:
        subprocess.run(["install_name_tool", "-change", dep,
                        f"@executable_path/../Frameworks/{name}", path],
                       check=True, capture_output=True)
    for name in bundled.values():
        path = os.path.join(frameworks, name)
        subprocess.run(["install_name_tool", "-id", f"@executable_path/../Frameworks/{name}", path],
                       check=True, capture_output=True)

    print(f"  Bundled {len(bundled)} libraries into Contents/Frameworks")


if __name__ == "__main__":
    main()
