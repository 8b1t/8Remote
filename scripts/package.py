#!/usr/bin/env python3
"""Create a source + development-build snapshot without caches or credentials."""
from pathlib import Path
from datetime import date
import hashlib
import os
import zipfile

root = Path(__file__).resolve().parents[1]
destination = root.parent / 'outputs' / f'8Remote_Alpha_{date.today().isoformat()}.zip'
destination.parent.mkdir(parents=True, exist_ok=True)
excluded = {'.build', 'target', '.git', 'xcuserdata', 'builds', '__pycache__', 'ReleaseKit', 'Website', 'GitHubSource', 'release-research', 'marketing', 'brag-output'}
files = []
for directory, names, filenames in os.walk(root):
    names[:] = sorted(n for n in names if n not in excluded and not n.endswith(('.app', '.xcarchive', '.xcresult', '.dSYM')))
    for name in sorted(filenames):
        p = Path(directory) / name
        if name == '.DS_Store' or (name.startswith('.env') and not name.endswith('.example')) or p.suffix.lower() in {'.p12', '.mobileprovision', '.pem', '.p8', '.provisionprofile', '.ipa', '.dmg', '.pkg', '.pfx', '.cer', '.der', '.key', '.xcuserstate'}:
            continue
        files.append((p, '8Remote/' + p.relative_to(root).as_posix()))

products = root / '.build/DerivedData/Build/Products'
for local, folder in [
    (products/'Debug/EightRemoteHost.app', 'macos/EightRemoteHost.app'),
    (products/'Debug/EightRemoteViewerMac.app', 'macos/EightRemoteViewerMac.app'),
    (products/'Debug-iphoneos/EightRemoteViewer.app', 'ios-unsigned/EightRemoteViewer.app'),
]:
    if not local.is_dir():
        raise SystemExit(f'Required build output is missing: {local.name}')
    for p in sorted(local.rglob('*')):
        if p.is_file():
            files.append((p, '8Remote/builds/' + folder + '/' + p.relative_to(local).as_posix()))
relay = root/'target/release/eightremote-relay'
if not relay.is_file():
    raise SystemExit('Required relay executable is missing')
files.append((relay, '8Remote/builds/macos/eightremote-relay'))

checksums = []
with zipfile.ZipFile(destination, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=6, strict_timestamps=False) as archive:
    for p, name in files:
        archive.write(p, name)
        checksums.append(hashlib.sha256(p.read_bytes()).hexdigest() + '  ' + name)
    archive.writestr('SHA256SUMS.txt', '\n'.join(checksums) + '\n')
with zipfile.ZipFile(destination) as archive:
    invalid = archive.testzip()
    if invalid:
        raise SystemExit(f'ZIP integrity error: {invalid}')
print(f'{destination}\n{len(files)} files, {destination.stat().st_size} bytes')
