#!/bin/bash
# The Mac app's third-party notices cover every crate the core library bundles, the Rust Standard Library's
# crates.io dependencies included, and the generator refuses a crate it has no licence for.
set -euo pipefail
cd "$(dirname "$0")/.."
notices=apple/MacHost/ThirdPartyNotices.txt
library=target/release/libeightremote_core.a
[ -f "$library" ] || cargo build --locked --offline --release -p eightremote-core
fail() { echo "FAIL $*" >&2; exit 1; }

python3 scripts/make-mac-notices.py --check >/dev/null || fail "the notices differ from the generator's output"
for crate in 'addr2line 0.25.0' 'adler2 2.0.1' 'cfg-if 1.0.1' 'gimli 0.32.0' 'hashbrown 0.15.4' 'libc 0.2.174' \
             'memchr 2.7.5' 'miniz_oxide 0.8.9' 'object 0.37.1' 'rustc-demangle 0.1.25'; do
    grep -q "^$crate (" "$notices" || fail "$notices does not list $crate"
done
grep -qF 'The compiler-builtins crate is available for use under both the MIT license' "$notices" \
    || fail "$notices lacks the compiler-builtins licence"
grep -qF 'END OF TERMS AND CONDITIONS' "$notices" || fail "$notices lacks the Apache License 2.0 text"
grep -qF 'Copyright 2010-2014 Rich Geldreich and Tenacious Software LLC' "$notices" || fail "$notices lacks miniz_oxide's MIT notice"
grep -qF 'UNICODE LICENSE V3' "$notices" || fail "$notices lacks the Unicode licence for the standard library's tables"
python3 -I - "$notices" <<'PY' || fail "a line repeats directly after itself"
import sys
lines = [line for line in open(sys.argv[1]).read().splitlines() if line.strip() and set(line) != {"-"}]
sys.exit(any(a == b for a, b in zip(lines, lines[1:])))
PY

# Libraries that must be refused: a crates.io crate with no licence entry, an unknown crate, no crates.io
# crate at all, and a member that is not a crate's object file.
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
refused() {
    local expect="$1"; shift
    rm -rf "$scratch/members" "$scratch/fake.a"; mkdir "$scratch/members"
    for member in "$@"; do : > "$scratch/members/$member"; done
    (cd "$scratch/members" && ar -qS "$scratch/fake.a" "$@" 2>/dev/null)
    if output=$(python3 scripts/make-mac-notices.py --check --library "$scratch/fake.a" 2>&1); then
        fail "a library with $* was accepted"
    fi
    grep -qF -- "$expect" <<<"$output" || fail "the refusal of $* did not mention '$expect': $output"
}
# Members named after the toolchain's own rlibs, as a real build names them.
member() {
    local rlib; rlib=$(cd "$(rustc --print target-libdir)" && ls "lib$1"-*.rlib | head -1)
    local hash=${rlib#lib$1-}; hash=${hash%.rlib}
    echo "$1-$hash.$1.0123456789abcdef-cgu.0.rcgu.o"
}
std=$(member std); core=$(member core); gimli=$(member gimli); getopts=$(member getopts)
refused getopts "$std" "$getopts"
refused mystery "$std" "$gimli" "mystery-0123456789abcdef.mystery.0123456789abcdef-cgu.0.rcgu.o"
refused 'No crates.io crate' "$std" "$core"
refused weird.o "$std" "$gimli" weird.o
refused 0123456789abcdef-stray.o "$std" "$gimli" 0123456789abcdef-stray.o
git_free_diff=$(python3 scripts/make-mac-notices.py --check 2>&1) || fail "the real library is refused: $git_free_diff"
echo "PASS Mac notices: 10 crates.io crates of the Rust Standard Library, compiler-builtins and Apache-2.0 texts present; 5 bad libraries refused"
