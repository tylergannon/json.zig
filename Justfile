set positional-arguments

default:
    @just --list

[private]
pin:
    @set -e; expected=$(cat .zigversion); actual=$(zig version); \
    if [ "$actual" != "$expected" ]; then \
        echo "Expected Zig $expected, found $actual" >&2; exit 1; \
    fi

# Keep the incremental compiler and Debug tests running while editing.
watch: pin
    exec zig build test -fincremental --watch --debounce 5

# Run all test and fixture suites in Debug and ReleaseSafe.
check: pin
    exec zig build check --summary all

# Run randomized stability, adversarial, and Map suites in ReleaseSafe.
fuzz: pin
    exec zig build fuzz --summary all

# Run the standalone 5-workload benchmark in ReleaseFast.
bench: pin
    exec zig build bench -Doptimize=ReleaseFast

# Compare against std.json and optionally lalinsky/json.zig (pass path or set LALINSKY_JSON_ZIG).
bench-compare lalinsky="": pin
    #!/usr/bin/env bash
    set -euo pipefail
    target="${1:-${LALINSKY_JSON_ZIG:-}}"
    if [ -n "$target" ]; then
        exec zig build bench-compare -Doptimize=ReleaseFast "-Dlalinsky=$target"
    else
        exec zig build bench-compare -Doptimize=ReleaseFast
    fi
