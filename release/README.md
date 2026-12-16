# Local Apple release preparation

These tools never upload builds, create certificates or register devices. Keep signing material outside the checkout. Provide your existing Apple team through the local Xcode project or the DEVELOPMENT_TEAM environment variable. Use registered identifiers belonging to that team.

## iPhone and iPad

Run `bash scripts/archive-apple.sh ios` to create a Release archive. Xcode may sign an archive for development before re-signing it for distribution. Verify the exported build separately.

```sh
xcodebuild -exportArchive \
  -archivePath ReleaseKit/iOS/8Remote.xcarchive \
  -exportPath ReleaseKit/iOS/Export \
  -exportOptionsPlist release/Export-AppStore.plist
```

This requests a local App Store Connect export with automatic signing. A matching distribution profile is required. It does not request provisioning updates, change the build number or upload anything.

## Mac

Use a Developer ID Application signing identity for the selected team. Check notices against the installed Rust library. If the toolchain changed, regenerate them using `python3 scripts/make-mac-notices.py` and review the changes.

```sh
python3 scripts/make-mac-notices.py --check
bash scripts/archive-apple.sh mac
bash scripts/package-mac.sh
```

The scripts build the native library, archive a hardened and timestamped app, sign a disk image, mount the image read-only and verify its contents. The result under `ReleaseKit/Mac` is a candidate. Complete Apple notarization, staple and verify the ticket, recompute the download checksum after stapling, and test on a clean Mac before distribution. An existing archive or disk image is preserved.

For an official release, confirm the contact information, support and privacy pages, export compliance, privacy responses, version numbers and review instructions. Keep the iOS and Mac builds compatible.
