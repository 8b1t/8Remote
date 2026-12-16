#!/usr/bin/env python3
"""Build the Mac application's notices using the local Rust toolchain and locked sources."""
import json
import subprocess
import pathlib
import re
import sys

root = pathlib.Path(__file__).resolve().parents[1]
destination = root / "apple/MacHost/ThirdPartyNotices.txt"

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
notices.append("\n".join(text.parts))
body = ("\n\n" + ("-" * 68) + "\n\n").join(notices) + "\n"
if "--check" in sys.argv:
    if destination.read_text() != body:
        sys.exit("Notices differ from the local Rust toolchain. Regenerate and review them before release.")
else:
    destination.write_text(body)
print(len(visited)-1, "Rust dependencies plus standard library covered.")
