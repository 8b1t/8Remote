#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/quic-replay-test"
mkdir -p "$build_dir"
for name in server other; do
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes         -keyout "$build_dir/$name.key" -out "$build_dir/$name.pem" -days 1 -subj /CN=localhost         -addext subjectAltName=DNS:localhost -addext basicConstraints=critical,CA:FALSE         -addext keyUsage=critical,digitalSignature -addext extendedKeyUsage=serverAuth > /dev/null 2>&1
    openssl x509 -in "$build_dir/$name.pem" -outform DER -out "$build_dir/$name.der"
    chmod 600 "$build_dir/$name.key"
done
openssl pkcs12 -export -out "$build_dir/server.p12" -inkey "$build_dir/server.key"     -in "$build_dir/server.pem" -passout pass:fixture-only
chmod 600 "$build_dir/server.p12"
cargo build --locked --offline --release -p eightremote-core
xcrun swiftc -DDEBUG -O -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0     -module-cache-path .build/module-cache apple/Shared/*.swift apple/Tests/QuicReplayTransportProbe.swift     target/release/libeightremote_core.a -o "$build_dir/probe"
"$build_dir/probe" "$build_dir/server.p12" "$build_dir/server.der" "$build_dir/other.der"
