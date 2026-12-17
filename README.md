# json.zig

A comptime shape-specialized, single-allocation typed JSON codec and JSON Schema writer for **Zig 0.17.1**. Zero external dependencies.

> **Built with AI:** This library was designed, implemented, benchmarked, and red-teamed using AI coding agents under human direction and review.

- **Single-allocation decode:** `0` allocations on fixed shapes and `1` allocation (`0` remaps) on every dynamic shape — all decoded slices and strings live in one descending-alignment block allocated from `result_allocator`.
- **Strict by default:** RFC 8259 grammar, closed objects, strict RFC 3629 UTF-8 validation on both decode and encode (with opt-in `EncodeOptions{ .validate_utf8 = false }` for already-validated strings), exact 0-based error offsets and paths via `Diagnostic`, and shortest round-trip `f32`/`f64` formatting.
- **Built-in JSON Schema:** `Codec(T).writeSchema` emits JSON Schema directly from your Zig types, including tagged unions (discriminator first, payload fields in declaration order), recursive `$defs`/`$ref`, and per-field `json_schema` annotations.
- **Portable SIMD:** AVX2, SSSE3, baseline `x86_64` SSE2, and AArch64 NEON.

---

## Benchmarks

Measured on Linux `x86_64` (`AMD Ryzen 7 255`, Zen 4, AVX2 + BMI2, Zig `0.17.1`, `-Doptimize=ReleaseFast`, `-Dcpu=native`) against [`lalinsky/json.zig`](https://github.com/lalinsky/json.zig) (`443bd1c3`) and Zig `std.json`. Throughput is in **MiB/s** (`1,048,576 B/s`); warmup asserts bit-exact deep decode equality and matched null serialization (`.omit_null_fields = false`).

### Highlights

- **Memory & allocations:** **0 / 0** allocs/remaps on fixed shapes, **1 / 0** on every dynamic shape (vs up to `2,514 / 14` in `lalinsky/json.zig`). Packing 1,000 `Report` objects into one unreset arena (`slab_1000`) retains **272.5 KiB** (`1,000 / 0`) vs `lalinsky`'s **624.0 KiB** (`13,000 / 2,000`, **2.29× less RAM**) and `std.json`'s **292.4 KiB**.
- **Decode (Linux AVX2):** **17 / 17** wins vs `lalinsky/json.zig` (**1.13×–3.41×**; **2.34×–10.89×** vs `std.json`). Also **17 / 17** on portable baseline `-Dcpu=x86_64` SSE2 (**1.05×–3.26×**).
- **Encode — Strict UTF-8 (default `C.encode`):** **15 / 16** wins on Linux AVX2 (**12 / 12** warm-buffer workloads, including `raw_utf8_prose` at **11,036 MiB/s = 1.09×** while validating RFC 3629 UTF-8 against `lalinsky`'s unvalidated copy).
- **Encode — Trusted UTF-8 (`validate_utf8 = false`, apples-to-apples with `lalinsky`):** **16 / 16** wins on Linux AVX2 (**1.25×–2.39×**), portable `x86_64` SSE2 (**1.24×–1.95×**), and Apple M4 NEON (**1.47×–3.15×**).
- **Apple M4 (macOS, NEON):** **12 / 17** decode wins (up to **3.36×** on `fixed_struct` at **3,470 MiB/s** and **2.14×** on `small_answer` at **3,647 MiB/s**), **14 / 16** strict encode wins, and **16 / 16** trusted encode wins (peaking at **25,695 MiB/s** on `raw_utf8_prose`).

### Headline Decode & Allocations (`x86_64` AVX2, `ReleaseFast`)

| Workload | Bytes | `json.zig` | `lalinsky` | `std.json` | vs `lalinsky` | Allocs / Remaps (`ours` vs `lal`) |
|---|---:|---:|---:|---:|---:|---|
| `fixed_struct` | 159 | **2,678 MiB/s** | 786 MiB/s | 359 MiB/s | **3.41×** | **0 / 0** vs 0 / 0 |
| `small_answer` | 100 | **2,029 MiB/s** | 1,267 MiB/s | 425 MiB/s | **1.60×** | **1 / 0** vs 1 / 0 |
| `typical_report` | 427 | **1,365 MiB/s** | 983 MiB/s | 327 MiB/s | **1.39×** | **1 / 0** vs 13 / 2 |
| `raw_utf8_prose` | 3,529 | **4,795 MiB/s** | 1,828 MiB/s | 962 MiB/s | **2.62×** | **1 / 0** vs 28 / 3 |
| `numeric_array` | 20,567 | **1,586 MiB/s** | 795 MiB/s | 456 MiB/s | **1.99×** | **1 / 0** vs 5 / 11 |
| `wide64_shuffled` | 985 | **1,322 MiB/s** | 663 MiB/s | 155 MiB/s | **1.99×** | **1 / 0** vs 16 / 0 |
| `api_list_1000` (warm) | 156,043 | **2,094 MiB/s** | 1,303 MiB/s | 446 MiB/s | **1.61×** | **1 / 0** vs 2,514 / 14 |
| `api_list_1000_cold_smp` | 156,043 | **1,353 MiB/s** | 691 MiB/s | 391 MiB/s | **1.96×** | **1 / 0** vs 11 / 0 |
| `slab_1000` (unreset) | 427,000 | **1,109 MiB/s** | 777 MiB/s | 308 MiB/s | **1.43×** | **1,000 / 0 (272.5 KiB)** vs 13,000 / 2,000 (624.0 KiB) |

### Headline Encode (`x86_64` AVX2, `ReleaseFast`)

| Workload | Bytes | Strict (`encode`) | Trusted (`validate_utf8 = false`) | `lalinsky` | `std.json` | Strict vs `lal` | Trusted vs `lal` |
|---|---:|---:|---:|---:|---:|---:|---:|
| `fixed_struct` | 159 | **2,935 MiB/s** | — *(identical)* | 1,902 MiB/s | 805 MiB/s | **1.54×** | **1.54×** |
| `typical_report` | 427 | **4,899 MiB/s** | **6,190 MiB/s** | 3,686 MiB/s | 734 MiB/s | **1.33×** | **1.68×** |
| `ascii_prose` | 2,665 | **18,124 MiB/s** | **20,804 MiB/s** | 8,692 MiB/s | 1,332 MiB/s | **2.08×** | **2.39×** |
| `raw_utf8_prose` | 3,529 | **11,036 MiB/s** | **24,113 MiB/s** | 10,088 MiB/s | 1,072 MiB/s | **1.09×** | **2.39×** |
| `numeric_array` | 20,567 | **1,507 MiB/s** | — *(identical)* | 726 MiB/s | 597 MiB/s | **2.08×** | **2.08×** |
| `api_list_1000` | 156,043 | **4,777 MiB/s** | **4,901 MiB/s** | 2,462 MiB/s | 684 MiB/s | **1.94×** | **1.99×** |
| `stream_256_ascii_prose` | 2,665 | **12,941 MiB/s** | **15,168 MiB/s** | 7,791 MiB/s | 1,316 MiB/s | **1.66×** | **1.95×** |
| `stream_256_raw_utf8_prose` | 3,529 | 8,280 MiB/s | **16,122 MiB/s** | 9,228 MiB/s | 1,064 MiB/s | 0.90× | **1.75×** |

### Reproduce Benchmarks

```sh
# Standalone 5-workload benchmark
zig build bench -Doptimize=ReleaseFast

# Compare against std.json (and optionally lalinsky/json.zig)
zig build bench-compare -Doptimize=ReleaseFast
zig build bench-compare -Doptimize=ReleaseFast -Dlalinsky=/path/to/lalinsky-json.zig/src/json.zig

# Or via Justfile (checks .zigversion == 0.17.1)
just bench
just bench-compare /path/to/lalinsky-json.zig/src/json.zig
```

See [**`docs/benchmarks.md`**](docs/benchmarks.md) for the complete Linux AVX2, portable `x86_64` SSE2, and Apple M4 macOS tables, methodology, audit findings, and verification gates.

---

## Installation

Requires Zig `0.17.1`. Add `json.zig` to your `build.zig.zon`:

```sh
zig fetch --save "git+https://github.com/tylergannon/json.zig#main"
```

Wire the `"json"` module in `build.zig`:

```zig
const json_dep = b.dependency("json", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("json", json_dep.module("json"));
```

---

## Usage

```zig
const std = @import("std");
const json = @import("json");

const Answer = struct {
    ok: bool,
    note: ?[]const u8,
};

pub fn example(allocator: std.mem.Allocator, input: []const u8) !void {
    const C = json.Codec(Answer);

    // 1. Emit JSON Schema for Answer
    var schema_buf: std.Io.Writer.Allocating = .init(allocator);
    defer schema_buf.deinit();
    try C.writeSchema(&schema_buf.writer, .{});

    // 2. Decode into a single allocation from `allocator` (pass `&diag` or `null`)
    var segments: [8]json.Segment = undefined;
    var diag: json.Diagnostic = .{ .storage = &segments };
    const answer = C.decode(allocator, input, &diag) catch |err| {
        // On WireError, diag.reason, diag.offset, and diag.path describe the failure.
        return err;
    };

    // 3. Encode with strict RFC 3629 UTF-8 validation (default)
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try C.encode(&out.writer, answer);

    // 4. Optional: skip redundant UTF-8 re-validation on already-validated strings
    // (still escapes < 0x20, '"', '\\' and enforces NonFinite / DepthLimit)
    out.clearRetainingCapacity();
    try C.encodeWithOptions(&out.writer, answer, .{ .validate_utf8 = false });
}
```

### API Summary

- **`json.Codec(T)`** — `decode`, `decodeWithWorkspace`, `encode`, `encodeWithOptions`, `writeSchema`, and `Workspace`.
- **Diagnostics (`json.Diagnostic`, `json.Segment`):** Pass `null` for zero diagnostic overhead, or `&diag` to capture `reason`, 0-based byte `offset`, `path`, and `depth` on any `WireError`. Success and `ResourceError`s leave `diag` untouched.
- **Workspaces (`json.FixedWorkspace`, `json.ExpandableWorkspace`):** Reuse across calls with `decodeWithWorkspace`, or use `ExpandableWorkspace` for recursive and large unbounded types.
- **Dynamic string maps (`json.Map(V)`):** Bounded JSON objects with dynamic string keys (up to 256 entries), decoded into the same single result block.
- **Schema annotations:** Structs are closed by default; nullable fields still require their key unless annotated with `pub const json_schema = .{ .fields = .{ .note = .{ .required = false } } };` (or `.require_nullable_fields = false`).

---

## Testing & Verification

```sh
zig build test                  # Run all 6 test suites (unit, map, compile-fail, fuzz, adversarial, fixtures)
zig build check --summary all   # Run all suites in both Debug and ReleaseSafe (or: just check)
zig build fuzz --summary all    # Run fuzz, adversarial, and map suites in ReleaseSafe (or: just fuzz)
```

---

## Attributions

`json.zig`'s core architecture — single-block descending-alignment bucket layout, comptime type-graph analysis, quantized `Cell` workspaces, zero-overhead `Cursor(track_diag)` specialization, 1-pass text-only struct decoding, and all-runs fixed-field encoding — builds directly on algorithms and techniques from the following libraries, papers, and authors:

- **[`fast_float`](https://github.com/fastfloat/fast_float)** (Daniel Lemire, `@aqrit`, Noble Mushtak, and contributors — MIT / Apache-2.0 / Boost-1.0): SWAR 8- and 4-digit decimal parsing, power-of-10 / 651-entry `pow5_table_128` tables, and 128-bit Eisel–Lemire float conversion (`src/number.zig`).
- **[Zig Standard Library](https://github.com/ziglang/zig)** (`std/fmt/parse_float/convert_eisel_lemire.zig` — Zig contributors, MIT): Eisel–Lemire control-flow reference and cold `std.fmt.parseFloat` fallback (`src/number.zig`).
- **[`lalinsky/json.zig`](https://github.com/lalinsky/json.zig)** (Lukas Lalinsky — MIT): inline `*std.Io.Writer` buffer fast paths (`writeByte`/`writeAll`/`writeAllSlow` in `src/encode.zig`), inline `skipWs`, combined container loops, `tryToken` comptime word matching, predictive field dispatch, and piggybacked non-ASCII detection (`src/decode.zig`, `src/cursor.zig`).
- **[`simdjson`](https://github.com/simdjson/simdjson) & [`simdutf`](https://github.com/simdutf/simdutf)** (John Keiser, Daniel Lemire, Geoff Langdale, and contributors — MIT / Apache-2.0): Keiser–Lemire 2020 SIMD UTF-8 validation bitmasks and lookup tables, backslash parity, signed-`i8 < 0x20` ASCII span scanning, and bounds-checked fixed-width SIMD string stores (`src/encode.zig`, `src/cursor.zig`).
- **[`simd-lite/simd-json`](https://github.com/simd-lite/simd-json)** (Heinz Gies and contributors — MIT / Apache-2.0): AArch64 NEON `SHRN` 4-bit nibble packing (`src/cursor.zig`).
- **[Zmij](https://github.com/vitaut/zmij), Schubfach, Dragonbox, SWAR & `{fmt}`** (Victor Zverovich `vitaut/zmij`, MIT; Raffaello Giulietti, Schubfach; Junekey Jeon, Dragonbox; James Anhalt, SWAR 8-digit conversion; Kendall Willets, Andrei Alexandrescu, and `{fmt}`, `@clz` digit counting): clean-room comptime-table two-tier shortest round-trip `f32`/`f64` formatter and fast integer formatting (`src/zmij.zig`, `src/encode.zig`).
- **Additional prior art & test corpora:** William D. Clinger (1990 fast float path), [`glaze`](https://github.com/stephenberry/glaze), [`msgspec`](https://github.com/jcrist/msgspec), [`sonic-cpp`](https://github.com/bytedance/sonic-cpp), `json.h`, `JSONSki`, [`JSONTestSuite`](https://github.com/nst/JSONTestSuite) (Nicolas Seriot — MIT, conformance verification), and Python [`Faker`](https://github.com/joke2k/faker) (MIT — static sample fixture data in `fixtures/`).

---

## License

MIT License — see [LICENSE](LICENSE). Copyright (c) 2026 Tyler Gannon.
