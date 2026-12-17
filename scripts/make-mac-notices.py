#!/usr/bin/env python3
"""Build the Mac application's notices using the local Rust toolchain and locked sources.

The Rust Standard Library is linked into the core library, and with it the crates the standard library takes
from crates.io. The static library's members name every crate it bundles; each crates.io crate needs an entry
in STD_CRATE_LICENSES, so a toolchain update that brings a new one stops here until it is reviewed.
Usage: make-mac-notices.py [--check] [--library PATH]
"""
import json
import subprocess
import pathlib
import re
import sys

root = pathlib.Path(__file__).resolve().parents[1]
destination = root / "apple/MacHost/ThirdPartyNotices.txt"
library = root / "target/release/libeightremote_core.a"
if "--library" in sys.argv:
    library = pathlib.Path(sys.argv[sys.argv.index("--library") + 1]).resolve()

# The licence field of each version, read from crates.io (or the crate's own Cargo.toml) on 16 Dec 2026, and
# the licence used here. Keyed by version, so a toolchain update that changes one stops here for review.
# Apache-2.0 needs only its text, which follows the list, since none of these crates ships a NOTICE file; the
# Unlicense asks for nothing; MIT needs the crate's own copyright lines, kept in STD_MIT_HOLDERS.
STD_CRATE_LICENSES = {
    ("addr2line", "0.25.0"): ("Apache-2.0 OR MIT", "Apache-2.0"),
    ("adler2", "2.0.1"): ("0BSD OR MIT OR Apache-2.0", "Apache-2.0"),
    ("cfg-if", "1.0.1"): ("MIT OR Apache-2.0", "Apache-2.0"),
    ("gimli", "0.32.0"): ("MIT OR Apache-2.0", "Apache-2.0"),
    ("hashbrown", "0.15.4"): ("MIT OR Apache-2.0", "Apache-2.0"),
    ("libc", "0.2.174"): ("MIT OR Apache-2.0", "Apache-2.0"),
    ("memchr", "2.7.5"): ("Unlicense OR MIT", "the Unlicense"),
    ("miniz_oxide", "0.8.9"): ("MIT OR Zlib OR Apache-2.0", "the MIT License"),
    ("object", "0.37.1"): ("Apache-2.0 OR MIT", "Apache-2.0"),
    ("rustc-demangle", "0.1.25"): ("MIT/Apache-2.0", "Apache-2.0"),
}
# From the LICENSE file of that exact version. miniz_oxide carries the notices of the miniz C library it ports.
STD_MIT_HOLDERS = {
    ("miniz_oxide", "0.8.9"): ["Copyright 2013-2014 RAD Game Tools and Valve Software",
                               "Copyright 2010-2014 Rich Geldreich and Tenacious Software LLC",
                               "Copyright (c) 2017 Frommi", "Copyright (c) 2017-2024 oyvindln"],
}

def command(*args):
    return subprocess.check_output(args, cwd=root, text=True).strip()

metadata = json.loads(command("cargo", "metadata", "--format-version", "1", "--locked", "--offline"))
packages = {item["id"]: item for item in metadata["packages"]}
deps = {item["id"]: item["deps"] for item in metadata["resolve"]["nodes"]}
core = next(key for key, p in packages.items() if p["name"] == "eightremote-core")
visited = set()
def visit(key):
    if key in visited:
        return
    visited.add(key)
    for edge in deps[key]:
        if any(kind["kind"] is None for kind in edge["dep_kinds"]):
            visit(edge["pkg"])
visit(core)

notices = ["8Remote for Mac\nThird-party software notices",
           "The following components are distributed under their own licenses. "
           "This list also credits build-time dependencies of the native input library."]
for key in sorted(visited - {core}, key=lambda item: packages[item]["name"]):
    pkg = packages[key]
    folder = pathlib.Path(pkg["manifest_path"]).resolve().parent
    assert (root / "vendor") in folder.parents, pkg["name"]
    assert "MIT" in pkg["license"], pkg["name"]
    title = pkg["name"] + " " + pkg["version"]
    # Preserve all supplied notices and the extra Unicode data terms.
    for license_name in ("LICENSE-MIT", "LICENSE-UNICODE"):
        license_file = folder / license_name
        if license_name == "LICENSE-MIT" or license_file.exists():
            notices.append(title + "\n" + license_name + "\n\n" + license_file.read_text().strip())
rust = pathlib.Path(command("rustc", "--print", "sysroot")) / "share/doc/rustc"
mit = (rust / "licenses/MIT.txt").read_text().strip()
mit = re.sub(r"<year> <copyright holders>", "The Rust Project Developers", mit)
notices.append("The Rust Standard Library " + command("rustc","--version").split()[1] +
               "\nhttps://thanks.rust-lang.org\n\n" + mit)
# Include the toolchain's per-component notices where the standard library supplies them.
from html.parser import HTMLParser
class PlainText(HTMLParser):
    def __init__(self):
        super().__init__()
        self.parts = []
    def handle_data(self, data):
        if data.strip():
            self.parts.append(data.strip())
text = PlainText()
text.feed((rust / "COPYRIGHT-library.html").read_text())
# The page's title repeats as its first heading; keep one.
lines = [line for index, line in enumerate(text.parts) if index == 0 or line != text.parts[index - 1]]

# Which crates the static library bundles, by the names of its members.
if not library.is_file():
    sys.exit(f"No core library at {library}. Build it first: cargo build --locked --offline --release -p eightremote-core")
# A crate's objects carry the hash of its rlib, which tells the standard library's copy of a crate (in the
# toolchain) from the project's own (in target/release/deps); both copies of memchr are bundled.
ours = {packages[key]["name"].replace("-", "_") for key in visited}
toolchain_rlibs = pathlib.Path(command("rustc", "--print", "target-libdir"))
project_rlibs = root / "target/release/deps"
# C objects are accepted only by their exact names in the toolchain's compiler_builtins (compiler-rt).
builtins_rlibs = sorted(toolchain_rlibs.glob("libcompiler_builtins-*.rlib"))
if len(builtins_rlibs) != 1:
    sys.exit(f"Expected one compiler_builtins rlib in the toolchain, found {len(builtins_rlibs)}.")
builtins_objects = set(command("ar", "t", str(builtins_rlibs[0])).splitlines())
bundled = set()
for member in command("ar", "t", str(library)).splitlines():
    found = re.match(r"([A-Za-z0-9_]+)-([0-9a-f]{16})\.\1\.", member)
    if found:
        crate, rlib = found.group(1), f"lib{found.group(1)}-{found.group(2)}.rlib"
        if (toolchain_rlibs / rlib).is_file():
            bundled.add(crate)
        elif crate != "eightremote_core" and not (crate in ours and (project_rlibs / rlib).is_file()):
            sys.exit(f"The core library bundles {crate}, which is neither in the toolchain nor among our crates.")
    elif re.fullmatch(r"[0-9a-f]{16}-[A-Za-z0-9_]+\.o", member) and member in builtins_objects:
        bundled.add("compiler_builtins")  # compiler-rt objects built into compiler_builtins
    elif member != "__.SYMDEF" and not re.fullmatch(r"eightremote_core-[0-9a-f]{16}\.[a-z0-9]+\.rcgu\.o", member):
        sys.exit(f"Unrecognised member {member} in {library}. Review what it is before release.")
sysroot = pathlib.Path(command("rustc", "--print", "sysroot"))
std_lock = (sysroot / "lib/rustlib/src/rust/library/Cargo.lock").read_text()
std_packages = {}
for name, version, source in re.findall(r'\[\[package\]\]\nname = "([^"]+)"\nversion = "([^"]+)"\n(?:source = "([^"]+)")?', std_lock):
    std_packages.setdefault(name.replace("-", "_"), []).append((name, version, source))
external, mit_notices = [], []
# The MIT terms without the template's copyright line, for crates that bring their own.
mit_terms = "\n".join(line for line in (rust / "licenses/MIT.txt").read_text().strip().splitlines()
                      if "<copyright holders>" not in line).strip()
for crate in sorted(bundled):
    entries = std_packages.get(crate)
    if not entries:
        sys.exit(f"The core library bundles {crate} from the toolchain, which is not in the standard library's lock.")
    if len(entries) != 1:
        sys.exit(f"The standard library's lock holds {len(entries)} versions of {crate}; review which is bundled.")
    name, version, source = entries[0]
    if not source:
        continue  # in the Rust tree, covered by the standard library's own notice
    if (name, version) not in STD_CRATE_LICENSES:
        sys.exit(f"The core library bundles {name} {version} from crates.io, which has no entry in STD_CRATE_LICENSES.")
    field, used = STD_CRATE_LICENSES[(name, version)]
    external.append(f"{name} {version} ({field}), used under {used}")
    if used == "the MIT License":
        if (name, version) not in STD_MIT_HOLDERS:
            sys.exit(f"{name} {version} is used under MIT but has no copyright lines in STD_MIT_HOLDERS.")
        mit_notices.append(f"{name} {version}\nMIT License\n\n" + "\n".join(STD_MIT_HOLDERS[(name, version)]) + "\n\n" + mit_terms)
if not external:
    sys.exit(f"No crates.io crate of the standard library found in {library}; the notices would be incomplete.")
lines += ["", "\n".join(external)]
notices.append("\n".join(lines))
notices.append("Apache License 2.0, for the crates above that are used under it\n\n" +
               (rust / "licenses/Apache-2.0.txt").read_text().strip())
notices.extend(mit_notices)
notices.append("Unicode License v3, for the Unicode data tables in the Rust Standard Library "
               "(library/core/src/unicode/unicode_data.rs)\n\n" + (rust / "licenses/Unicode-3.0.txt").read_text().strip())
if "compiler_builtins" in bundled:
    builtins = sysroot / "lib/rustlib/src/rust/library/compiler-builtins/LICENSE.txt"
    notices.append("compiler-builtins, part of the Rust Standard Library\n\n" + builtins.read_text().strip())
body = ("\n\n" + ("-" * 68) + "\n\n").join(notices) + "\n"
if "--check" in sys.argv:
    if destination.read_text() != body:
        sys.exit("Notices differ from the local Rust toolchain. Regenerate and review them before release.")
else:
    destination.write_text(body)
print(len(visited)-1, "Rust dependencies plus the standard library and its", len(external), "crates.io crates covered.")
