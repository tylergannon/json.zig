# codec.zig

A comptime shape-specialized, single-allocation typed JSON codec, JSON Schema writer, and TOON encoder for **Zig 0.17.1**. Zero external dependencies.

> **Built with AI:** This library was designed, implemented, benchmarked, and red-teamed using AI coding agents under human direction and review.

- **Single-allocation decode:** `0` allocations on fixed shapes and `1` allocation (`0` remaps) on every dynamic shape — all decoded slices and strings live in one descending-alignment block allocated from `result_allocator`.
- **Strict by default:** RFC 8259 grammar, closed objects, strict RFC 3629 UTF-8 validation on both decode and encode (with opt-in `EncodeOptions{ .validate_utf8 = false }` for already-validated strings), exact 0-based error offsets and paths via `Diagnostic`, and shortest round-trip `f32`/`f64` formatting.
- **Built-in JSON Schema:** `Json(T).writeSchema` emits JSON Schema directly from your Zig types, including tagged unions (discriminator first, payload fields in declaration order), recursive `$defs`/`$ref`, and per-field `json_schema` annotations. The default output fits the strict structured-output modes of Anthropic, OpenAI, and Gemini.
- **TOON output:** `Toon(T).encode` writes the same value as [TOON](https://toonformat.dev/) (specification 4.4), the compact format for text a model reads. Encode only.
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

| Workload | Bytes | `codec.zig` | `lalinsky` | `std.json` | vs `lalinsky` | Allocs / Remaps (`ours` vs `lal`) |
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

Requires Zig `0.17.1`. Add `codec.zig` to your `build.zig.zon`:

```sh
zig fetch --save "git+https://github.com/tylergannon/json.zig#main"
```

Wire the `"codec"` module in `build.zig`:

```zig
const codec_dep = b.dependency("codec", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("codec", codec_dep.module("codec"));
```

---

## Usage

```zig
const std = @import("std");
const codec = @import("codec");

const Answer = struct {
    ok: bool,
    note: ?[]const u8,
};

pub fn example(allocator: std.mem.Allocator, input: []const u8) !void {
    const C = codec.Json(Answer);

    // A decoded value has no `deinit`: its strings and slices live in one block taken
    // from the allocator you pass, so decode into an arena and free the arena.
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();

    // 1. Emit JSON Schema for Answer
    var schema_buf: std.Io.Writer.Allocating = .init(allocator);
    defer schema_buf.deinit();
    try C.writeSchema(&schema_buf.writer, .{});

    // 2. Decode into a single allocation from the arena (pass `&diag` or `null`)
    var segments: [8]codec.Segment = undefined;
    var diag: codec.Diagnostic = .{ .storage = &segments };
    const answer = C.decode(arena.allocator(), input, &diag) catch |err| {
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

    // 5. The same value as TOON, for text a model will read
    out.clearRetainingCapacity();
    try codec.Toon(Answer).encode(&out.writer, answer);
}
```

### API Summary

- **`codec.Json(T)`** — `decode`, `decodeWithWorkspace`, `encode`, `encodeWithOptions`, `writeSchema`, and `Workspace`.
- **Freeing a decoded value:** There is no `free` or `deinit`. A value whose type has strings, slices, or maps owns one block from `result_allocator`, and the codec does not hand that block back. Decode into an `ArenaAllocator` (or another allocator you reset as a whole) and release it when you are done with the value. Passing a general-purpose allocator leaks the block. Types made only of fixed-size fields allocate nothing.
- **Diagnostics (`codec.Diagnostic`, `codec.Segment`):** Pass `null` for zero diagnostic overhead, or `&diag` to capture `reason`, 0-based byte `offset`, `path`, and `depth` on any `WireError`. Success and `ResourceError`s leave `diag` untouched.
- **Workspaces (`codec.FixedWorkspace`, `codec.ExpandableWorkspace`):** Reuse across calls with `decodeWithWorkspace`, or use `ExpandableWorkspace` for recursive and large unbounded types.
- **Dynamic string maps (`codec.Map(V)`):** Bounded JSON objects with dynamic string keys (up to 256 entries), decoded into the same single result block.
- **`codec.Toon(T)`** — `encode` and `encodeWithOptions`. See [TOON](#toon).
- **Schema options (`codec.SchemaOptions`):** `emit_integer_bounds`, `emit_array_lengths`, and `emit_max_items` turn on `minimum`/`maximum`, fixed-array `minItems`/`maxItems`, and slice `maxItems`. All default to off; see [Model provider compatibility](#model-provider-compatibility).
- **Schema annotations:** Structs are closed by default; nullable fields still require their key unless annotated with `pub const json_schema = .{ .fields = .{ .note = .{ .required = false } } };` (or `.require_nullable_fields = false`).

---

## Examples

[`examples/cli.zig`](examples/cli.zig) is a small CLI over the public API. It writes schemas, validates JSON, and converts JSON through the types in [`examples/types.zig`](examples/types.zig).

```sh
zig build example -- schema drawing
zig build example -- convert order examples/cases/order.json
zig build example -- toon issues examples/cases/issues.json
zig build example -- check review examples/cases/review.bad-enum.json
# invalid: UnknownEnum at byte 11, path .verdict   (exit status 1, which zig build reports as a failed step)
```

[`examples/cases`](examples/cases) holds inputs with the output each one must produce: the schema for each type, hand-written JSON with its canonical form and its TOON, and rejected inputs with the reported reason, offset, and path. `zig build examples` runs them all and compares.

`zig build prove` judges the codec with tools this project did not write: the [`jsonschema`](https://github.com/python-jsonschema/jsonschema) validator, Python's JSON parser, [JSONTestSuite](https://github.com/nst/JSONTestSuite), and [`@toon-format/toon`](https://github.com/toon-format/toon), the reference TOON implementation. It needs [`uv`](https://docs.astral.sh/uv/), Node with `npm`, and, the first time, network access. It checks that:

- everything the encoder writes is valid JSON, fits the published schema, and decodes back to the same bytes;
- the decoder accepts every document the validator accepts, with every value intact;
- the decoder rejects every document the validator rejects;
- all 188 invalid JSONTestSuite files are rejected, and the valid ones agree with the validator;
- the reference TOON decoder reads everything the TOON encoder writes back to the value in our JSON, and the reference TOON encoder writes that value as the same bytes, with each delimiter.

The decoder is stricter than JSON Schema in five places. The run reports each one it meets, with a count:

| Input | JSON Schema | codec.zig |
| --- | --- | --- |
| `1.0` or `1e2` in an integer field | Valid integer | `InvalidNumber` |
| A repeated object key | Allowed by RFC 8259 | `DuplicateKey` |
| Nesting deeper than 64 | Valid | `DepthLimit` |
| A `Map` with more than 256 keys | Valid | `MaxItemsExceeded` |
| A number literal that overflows `f64`, such as `1e400` | Valid number | `OutOfRange` |

Live steps send the example schemas to a real model and decode its replies. They need the provider's CLI, signed in:

```sh
zig build example-live-codex    # OpenAI strict structured outputs, through Codex
zig build example-live-claude   # Claude, through the Claude Code CLI
zig build example-live-gemini   # Gemini, through the Antigravity CLI
```

---

## TOON

`codec.Toon(T)` writes a value as [TOON](https://toonformat.dev/) (Token-Oriented Object Notation), following specification 4.4 (`codec.toon_spec_version`). It writes the TOON form of the JSON that `codec.Json(T).encode` writes for the same value: the same keys in the same order, the same nulls, omitted fields, and union discriminators. There is no TOON decoder.

```zig
try codec.Toon(Issues).encode(writer, issues);
try codec.Toon(Issues).encodeWithOptions(writer, issues, .{ .delimiter = .tab, .indent = 4 });
```

For [`examples/cases/issues.json`](examples/cases/issues.json), `zig build example -- toon issues examples/cases/issues.json` prints:

```
repo: acme/widgets
open: 3
closed: 41
items[3]{number,title,state,author}:
  212,Crash on empty input,open,dana
  209,"Docs: fix the \"quick start\", again",open,lee
  198,"404",open,sam
next[3]: issues view 212,issues list --state closed,issues --help
```

The specification fixes the layout from the shape of the data, so there is little to configure: the delimiter, the indentation, [how null fields are handled inside tables](#tables-with-null-fields), and [whether empty slices are omitted](#omitting-empty-slices):

| Value | Layout |
| --- | --- |
| Slice of primitives | One line: `next[3]: a,b,c` |
| Slice of structs with primitive or nested-struct fields | Table: keys once in the header, one row per item |
| Struct or `Map` whose values are all structs with the same keys (two or more) | Keyed table: `depots[2:]{x,y}:` then `north: 0,10` |
| Any other slice | List: one `- ` item per element |

Where the Zig type settles the layout, the choice is made at compile time. Where it does not, the encoder compares the values first: a slice of structs with an optional struct field, a field marked not required, a tagged union, or a `Map` is a table only while every element has the same keys. [`fleet.toon`](examples/cases/fleet.toon) and [`fleet.mixed.toon`](examples/cases/fleet.mixed.toon) show the same type both ways. A struct is a keyed table only while every field it writes holds a struct: two optional scalars, or two optional structs that are both null, are ordinary `key: value` lines, as in [`tail.two.toon`](examples/cases/tail.two.toon) and [`tail.open.toon`](examples/cases/tail.open.toon), while [`tail.toon`](examples/cases/tail.toon) has `span` as a keyed table.

### Tables with null fields

A field marked not required is left out when it is null, in TOON as in JSON. Rows that leave out different fields have different keys, so they are a list, not a table. `ToonOptions.tabular_nulls` (type `codec.ToonTabularNulls`, replacing pre-0.3 `absent_as_null`) controls how null fields are handled **inside tables and keyed tables only** — root objects, standalone nested structs, list items, and the outer container of a keyed table always follow `Json(T).encode`'s omission rules:

- `.strict` (default): exact TOON 4.4 form of `Json(T).encode`.
- `.fill_cells`: in tables and keyed tables, omitted non-required fields that are null are written as `null` cells so every row has the same keys and stays a table.
- `.drop_null_columns`: like `.fill_cells`, plus any struct or union column (required or not — including an optional struct or a nested struct whose leaves are all null) whose value is `null` in every row is dropped from the header and rows. If dropping would leave no columns, the table falls back to `.fill_cells` so every row stays visible. `Map` keys are data and are never filled or dropped.

```zig
try codec.Toon(Sessions).encodeWithOptions(writer, sessions, .{ .tabular_nulls = .fill_cells });
try codec.Toon(Sessions).encodeWithOptions(writer, sessions, .{ .tabular_nulls = .drop_null_columns });
```

For [`examples/cases/sessions.json`](examples/cases/sessions.json), where open sessions have no `closed_ms` and `effort` is not always set, `zig build example -- toon sessions examples/cases/sessions.json --tabular-nulls fill_cells` prints:

```
sessions[6]{id,state,release,effort,started_ms,closed_ms}:
  session_008445da6a8c0ab2,closed,archived,high,1766400000000,1766403600000
  session_1f3b9c0e77a2d410,open,current,null,1766410000000,null
  session_5a6e21c4b9d0f833,closed,archived,null,1766420000000,1766420900000
  session_9d02ab47e1c35f66,open,current,low,1766430000000,null
  session_c7714e09a2b8d355,closed,current,medium,1766440000000,1766447200000
  session_e4b0f2d6913c7a08,open,current,null,1766450000000,null
```

That is 479 bytes. Without the option the same value is the 760-byte list in [`sessions.toon`](examples/cases/sessions.toon), and its JSON is 726 bytes. When every session is open ([`sessions.open.json`](examples/cases/sessions.open.json)), `--tabular-nulls drop_null_columns` also drops `closed_ms` ([`sessions.open.drop-null-columns.toon`](examples/cases/sessions.open.drop-null-columns.toon)).

Both non-strict modes are off by default because the output is then no longer the TOON form of the JSON (`.fill_cells` adds `null` cells; `.drop_null_columns` omits all-null columns, including required nullable fields on portable structs as in [`review.no-suggestions.drop-null-columns.toon`](examples/cases/review.no-suggestions.drop-null-columns.toon)). An optional struct field that is null in some rows and set in others still makes a list, since a `null` and an object cannot share a column, and list items keep normal omission ([`crew.uneven.fill-cells.toon`](examples/cases/crew.uneven.fill-cells.toon), [`crew.uneven.drop-null-columns.toon`](examples/cases/crew.uneven.drop-null-columns.toon)).

### Omitting empty slices

Set `ToonOptions.omit_empty_slices = true` to omit struct and union payload fields whose value is an empty slice or zero-length array (`[]`, including a non-null optional holding an empty slice). Empty strings (`[]const u8`), `Map` entries, root arrays, and array elements are never omitted, and an omitted empty slice is never filled with `null` by `tabular_nulls`. Omission runs before layout detection, so a slice of structs whose empty array fields are all omitted can render as a table ([`jobs.drop-null-columns.omit-empty.toon`](examples/cases/jobs.drop-null-columns.omit-empty.toon)). Note that for a non-required optional slice field (`?[]const T`), omitting empty slices makes `null` and `[]` indistinguishable in the output.

`encode` checks the whole value before it writes, with the limits the JSON encoder has: `error.NonFinite`, `error.InvalidText`, `error.DepthLimit`, `error.DuplicateKey`, and `error.MaxItemsExceeded`. The output has no trailing newline.

Three places differ from the reference implementation, [`@toon-format/toon`](https://github.com/toon-format/toon):

| Value | Reference implementation | codec.zig |
| --- | --- | --- |
| Integer past 2^53 in an integer field | Rounded to the nearest `f64` | Every digit written |
| `NaN` or infinity | Written as `null` | `error.NonFinite`, as in JSON |
| `Map` with keys like `"42"` among other keys | JavaScript objects move such keys ahead of the others | Keys stay in the order of the value |

---

## Model provider compatibility

By default `writeSchema` stays inside the JSON Schema subset that the strict structured-output modes of Anthropic, OpenAI, and Gemini all accept:

- Tagged unions and optionals are `anyOf` (never `oneOf`), with no `type` or `properties` beside it. Each union arm pins the discriminator with a single-value `enum`, so the arms stay mutually exclusive.
- Every object is closed (`additionalProperties: false`) and lists all its keys in `required`; a nullable field is a required key that allows `null`.
- `$ref` has no sibling keywords. A described field that points at a recursive type wraps the reference in a one-branch `anyOf`.
- `minimum`/`maximum`, `minItems`, and `maxItems` are left out, because Anthropic rejects them with a 400. The limit goes into `description` instead (`"Integer from 0 to 255."`, `"Exactly 3 items."`, `"At most 5 items."`), and decode still enforces it. Set the `SchemaOptions` flags to emit the keywords for OpenAI or Gemini.

Some Zig types have no schema that every provider accepts. These are choices to make in your types:

| Type | Anthropic | OpenAI strict | Gemini |
| --- | --- | --- | --- |
| Recursive type (`$defs` cycle) | Rejected | Accepted | Accepted; make the recursive reference nullable |
| `codec.Map(V)` (schema-valued `additionalProperties`) | Rejected | Rejected | Accepted |
| Root that is not a struct (union, slice, scalar, optional) | Accepted | Rejected: the root must be an object | Not documented |
| Field with `.required = false` | Accepted, up to 24 per request | Rejected: every key must be required | Accepted |

For a portable schema, wrap a non-struct root in a struct, replace a map with a slice of `{ key, value }` structs, and flatten a tree into a slice whose items name their parent. Anthropic also caps a request at 16 `anyOf` parameters (optionals and unions) on Claude 5.5 and earlier models, and OpenAI caps nesting at 10 levels.

The decoder accepts object keys in any order, so it reads strict tool inputs, which providers may reorder.

---

## Testing & Verification

```sh
zig build examples              # Run the example CLI over examples/cases and compare its output
zig build test                  # Run the examples and every test suite
zig build check --summary all   # The same in both Debug and ReleaseSafe (or: just check)
zig build fuzz --summary all    # Run fuzz, adversarial, and map suites in ReleaseSafe (or: just fuzz)
```

---

## Attributions

`codec.zig`'s core architecture — single-block descending-alignment bucket layout, comptime type-graph analysis, quantized `Cell` workspaces, zero-overhead `Cursor(track_diag)` specialization, 1-pass text-only struct decoding, and all-runs fixed-field encoding — builds directly on algorithms and techniques from the following libraries, papers, and authors:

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
