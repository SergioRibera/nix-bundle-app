"""Compare nix-bundle-app's renders of the imported istmo services with
istmo-build's own renders of the same contracts.

Usage: istmo-services-compare.py <istmo fixtures dir> <rendered dir>

systemd: the directives of each section, as a multiset (order is free).
launchd: the parsed property lists.
Windows: what `sc.exe` registers, field by field; the program is the
installed `<binary>.exe` next to the batch file instead of `exec_path`.
"""

import plistlib
import re
import shlex
import sys
from collections import Counter
from pathlib import Path

ISTMO, RENDERED = (Path(p) for p in sys.argv[1:3])

SERVICES = {
    "coordinator": "dev.acequia.coordinator",
    "system_daemon": "com.example.myapp.indexer",
}

failures = []


def check(what, ours, theirs):
    if ours != theirs:
        failures.append(f"{what}:\n  nix-bundle-app: {ours!r}\n  istmo:          {theirs!r}")


def unit_sections(text):
    sections, current = {}, None
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("["):
            current = sections.setdefault(line, Counter())
        else:
            current[line] += 1
    return sections


def ps1_registration(text, name):
    """The `sc.exe` calls of istmo's PowerShell install script."""
    reg = {}
    for line in text.splitlines():
        if line.startswith(f"sc.exe create {name} "):
            words = shlex.split(line[len(f"sc.exe create {name} ") :], posix=True)
            args = dict(zip(words[0::2], words[1::2]))
            command = shlex.split(args.pop("binPath="))
            reg["program"] = Path(command[0]).name
            reg["args"] = command[1:]
            reg["start"] = args.pop("start=")
            reg["display"] = args.pop("DisplayName=")
            reg["depend"] = args.pop("depend=", "")
            reg["obj"] = args.pop("obj=", "LocalSystem")
            reg["password"] = args.pop("password=", None)
            assert not args, args
        elif line.startswith(f"sc.exe description {name} "):
            reg["description"] = shlex.split(line)[-1]
        elif line.startswith(f"sc.exe failure {name} "):
            reg["failure"] = line.split(f"sc.exe failure {name} ", 1)[1]
        elif line == f"sc.exe failureflag {name} 1":
            reg["failureflag"] = True
        elif line.startswith("New-ItemProperty") and f"\\Services\\{name}'" in line:
            values = re.search(r"-Value @\((.*)\) -PropertyType", line).group(1)
            reg["env"] = sorted(shlex.split(values.replace(",", " ")))
    return reg


def bat_registration(text, name):
    """The `sc` / `reg` calls of the NSIS install batch file."""
    reg = {}
    # Join the `^` continuations of `sc create`.
    text = re.sub(r"\^\n\s*", "", text)
    for line in text.splitlines():
        line = line.strip()
        if line.startswith(f'sc create "{name}" '):
            rest = line[len(f'sc create "{name}" ') :]
            binpath = re.match(r'binPath= "((?:\\"|[^"])*)" ', rest)
            rest = rest[binpath.end() :]
            command = shlex.split(binpath.group(1).replace('\\"', '"'))
            program = command[0].removeprefix("%~dp0")
            reg["program"] = program.removesuffix(".exe")
            reg["args"] = command[1:]
            words = shlex.split(rest, posix=True)
            args = dict(zip(words[0::2], words[1::2]))
            reg["start"] = args.pop("start=")
            reg["display"] = args.pop("DisplayName=")
            reg["depend"] = args.pop("depend=", "")
            reg["obj"] = args.pop("obj=")
            reg["password"] = args.pop("password=", None)
            assert args.pop("error=") == "normal"
            assert not args, args
        elif line.startswith(f'sc description "{name}" '):
            reg["description"] = shlex.split(line)[-1]
        elif line.startswith(f'sc failure "{name}" '):
            reg["failure"] = line.split(f'sc failure "{name}" ', 1)[1]
        elif line == f'sc failureflag "{name}" 1':
            reg["failureflag"] = True
        elif line.startswith("reg add") and f"\\Services\\{name}\"" in line:
            values = re.search(r'/d "([^"]*)"', line).group(1)
            reg["env"] = sorted(values.replace("%%", "%").split("\\0"))
    return reg


bat = (RENDERED / "install-services.bat").read_text()
for key, label in SERVICES.items():
    check(
        f"{label}: systemd unit",
        unit_sections((RENDERED / f"{label}.service").read_text()),
        unit_sections((ISTMO / f"{key}.service").read_text()),
    )
    with open(RENDERED / f"{label}.plist", "rb") as ours, open(ISTMO / f"{key}.plist", "rb") as theirs:
        check(f"{label}: launchd plist", plistlib.load(ours), plistlib.load(theirs))
    check(
        f"{label}: Windows service",
        bat_registration(bat, label),
        ps1_registration((ISTMO / f"{key}-install.ps1").read_text(), label),
    )

if failures:
    print("\n".join(failures), file=sys.stderr)
    sys.exit(1)
print(f"{len(SERVICES)} services match istmo's renders")
