# 8Remote

Control a Mac from your iPhone, iPad or another Mac. Share one display, pair with a QR code or an invite, and decide on the Mac whether to allow remote input.

[Overview and demo](https://8b1t.github.io/8remote-site/) · [Setup and support](https://8b1t.github.io/8remote-site/support.html) · [Privacy](https://8b1t.github.io/8remote-site/privacy.html) · [Report a vulnerability](SECURITY.md)

**Version 0.2.0 for Mac.** The signed and notarized app is on the [releases page](https://github.com/8b1t/8Remote/releases/latest). The iPhone and iPad app is in the [App Store](https://apps.apple.com/app/id6848340782). This repository contains the source and test tools.

## Use the apps

1. Open **Share** on the Mac. Grant Screen Recording, then choose **Start Sharing** on a trusted local network. One-time sharing needs private IPv4 addresses on a network that lets devices reach each other.
2. Show **QR Code** and scan it inside 8Remote on your iPhone or iPad. Alternatively, choose **Copy Invite** and paste it into the viewer.
3. To control the Mac, allow 8Remote to control it and enable **Allow remote input**. The permission is Accessibility on macOS 15 and 26, Device Control and Data Access on macOS 27.0 to 27.2, and System & App Protection Override (added with **+**) on macOS 27.3 and later. Tap to click, drag to select, scroll with two fingers, or use a compatible keyboard and pointer. The Mac can keep a session view-only.
4. Choose **Disconnect** on the viewer to end a session. Choose **Stop Sharing** on the Mac to stop listening.

For later access, connect both devices to your own Tailscale network. Enable the reusable pairing option on the Mac before starting a share, pair once, then choose **Save Host**. The Mac must remain awake, unlocked and sharing. **Forget** removes a saved entry from one viewer. **Reset Pairing** on the Mac revokes the reusable pairing everywhere.

## Build on Apple silicon

Use macOS 15 or later, Xcode with the iOS SDK, Rust and Cargo. The development builds use Xcode 26.3 and Rust 1.90. The checked-in Xcode project and vendored Rust crates let you build locally without downloading dependencies. Run these commands from the repository root.

```sh
bash scripts/build.sh
```

This produces unsigned development builds under `.build/DerivedData/Build/Products`. To run a signed build, open `EightRemote.xcodeproj`, select your own team and, for a device install, choose your own available bundle identifier. Run `cargo build --release --locked --offline -p eightremote-core` before building the Mac host directly from Xcode.

| Scheme | Platform | Purpose |
| --- | --- | --- |
| EightRemoteHost | Apple silicon, macOS 15+ | Share a screen or connect to another Mac |
| EightRemoteViewer | iOS or iPadOS 17+ | Connect to the Mac |
| EightRemoteViewerMac | macOS 15+ | Standalone viewer for development |

## What runs where

- The Mac uses ScreenCaptureKit, VideoToolbox and a Rust input validator. The Apple viewers use hardware video decoding and AV or Metal rendering.
- Sessions use authenticated, encrypted TCP between paired endpoints. On a direct connection the picture and pointer moves can also go over UDP, encrypted with a key derived from the same pairing secret. The protocol uses CryptoKit for the handshake and session keys. The protocol has not been independently audited. Treat every invite as a credential.
- The optional Rust relay is for trusted private networks. Routing metadata is visible to the relay. Do not expose it publicly. See the [relay notes](deploy/README.md) and [protocol details](docs/CONTRACT.md).
- Diagnostic transport comparisons are development tools. The optional Windows host in `windows-host/` is experimental and outside the Apple release.

## Check a checkout

```sh
cargo test --locked --offline --workspace
bash scripts/test-shared.sh --network
cargo test --locked --offline -p eightremote-relay -- --ignored
bash scripts/test-hardware.sh
```

The network tests use local fixtures. The hardware probe checks the video and rendering pipeline with synthetic frames. It does not exercise physical input, macOS screen consent or end-to-end display latency. See [testing](docs/TESTING.md) for additional checks.

## Distribution

Local archive and packaging steps are in [release/README.md](release/README.md). The [website repository](https://github.com/8b1t/8remote-site) is separate. The bundled help and privacy articles are in [Guide.json](apple/UI/Guide.json).

Source visibility does not grant a redistribution license. See [licensing](LICENSE.md).
