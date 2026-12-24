#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p .build/windows-interop .build/module-cache dist

echo "=== 0. Go vet (macOS + Windows x64 targets) ==="
(cd windows-host && go vet ./...)
(cd windows-host && GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go vet ./...)

echo "=== 1. Go unit tests (crypto, RFC8439 ChaChaPoly, protocol, AnnexB->AVCC, input, NV12, QR) ==="
(cd windows-host && go test -v ./...)

echo "=== 2. Compile Swift interop probe against existing Apple Shared/VideoDecoder ==="
xcrun swiftc -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 \
    -module-cache-path "$PWD/.build/module-cache" \
    apple/Shared/CryptoSession.swift apple/Shared/Protocol.swift apple/Shared/SecureChannel.swift \
    apple/Viewer/VideoDecoder.swift apple/MacHost/HostVideoEncoder.swift \
    windows-host/interop_probe.swift \
    -o .build/windows-interop/interop-probe

.build/windows-interop/interop-probe --emit-annexb .build/windows-interop/fixture.h264

echo "=== 3. Run live Go Host <-> Swift Viewer SecureChannel + VideoDecoder interop test ==="
TEST_KEY="qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqo"
(cd windows-host && go build -o "$OLDPWD/.build/windows-interop/go-host-mac" .)
.build/windows-interop/go-host-mac \
    --host 127.0.0.1 --port 49876 --no-qr \
    --test-secret "$TEST_KEY" \
    --test-annexb "$PWD/.build/windows-interop/fixture.h264" \
    --test-size 320x180 > .build/windows-interop/host.log 2>&1 &
HOST_PID=$!
trap 'kill "$HOST_PID" 2>/dev/null || true' EXIT

# Wait briefly for listener socket + invite line.
for _ in $(seq 1 40); do
    if grep -q "eightremote://connect" .build/windows-interop/host.log 2>/dev/null; then
        break
    fi
    sleep 0.1
done
INVITE=$(grep -m1 "eightremote://connect" .build/windows-interop/host.log)
.build/windows-interop/interop-probe "$INVITE"
wait "$HOST_PID" || true
trap - EXIT
rm -rf .build/windows-interop

echo "=== 4. Cross-compile standalone Windows x64 GUI executable ==="
(cd windows-host && GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -buildvcs=false -trimpath -ldflags="-s -w -H=windowsgui" -o "$OLDPWD/dist/8RemoteHost.exe" .)
file dist/8RemoteHost.exe
ls -lh dist/8RemoteHost.exe
shasum -a 256 dist/8RemoteHost.exe
