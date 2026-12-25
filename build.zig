const std = @import("std");

const test_suites = .{
    .{ "test-unit", "Run unit and contract tests", "tests/main.zig", true, false },
    .{ "test-map", "Run Map(V) unit, encode-bounds, UAF, and adversarial tests", "tests/map.zig", false, false },
    .{ "test-compile-fail", "Run compile-fail contract tests", "tests/compile_fail.zig", false, true },
    .{ "test-fuzz", "Run randomized round-trip stability tests", "tests/fuzz.zig", true, false },
    .{ "test-adversarial", "Run invalid and adversarial input tests", "tests/adversarial.zig", true, false },
};

/// Example types that have `<name>.json`, `<name>.canonical.json` and `<name>.schema.json`
/// in examples/cases.
const example_types = .{ "review", "drawing", "order", "tree", "env", "issues", "fleet", "crew", "sessions", "tail", "jobs" };

/// TOON cases: type name, input file, arguments after it, and the file holding the expected
/// output, all in examples/cases. Every type in `example_types` also has `<name>.toon`.
const example_toon_cases = .{
    .{ "fleet", "fleet.mixed.json", &[_][]const u8{}, "fleet.mixed.toon" },
    .{ "crew", "crew.uneven.json", &[_][]const u8{}, "crew.uneven.toon" },
    .{ "crew", "crew.uneven.json", &[_][]const u8{ "--tabular-nulls", "fill_cells" }, "crew.uneven.fill-cells.toon" },
    .{ "crew", "crew.uneven.json", &[_][]const u8{ "--tabular-nulls", "drop_null_columns" }, "crew.uneven.drop-null-columns.toon" },
    .{ "sessions", "sessions.json", &[_][]const u8{ "--tabular-nulls", "fill_cells" }, "sessions.fill-cells.toon" },
    .{ "sessions", "sessions.open.json", &[_][]const u8{ "--tabular-nulls", "drop_null_columns" }, "sessions.open.drop-null-columns.toon" },
    .{ "tail", "tail.two.json", &[_][]const u8{}, "tail.two.toon" },
    .{ "tail", "tail.open.json", &[_][]const u8{}, "tail.open.toon" },
    .{ "tail", "tail.open.json", &[_][]const u8{ "--tabular-nulls", "fill_cells" }, "tail.open.fill-cells.toon" },
    .{ "review", "review.no-suggestions.json", &[_][]const u8{ "--tabular-nulls", "drop_null_columns" }, "review.no-suggestions.drop-null-columns.toon" },
    .{ "jobs", "jobs.json", &[_][]const u8{ "--tabular-nulls", "fill_cells", "--omit-empty-slices" }, "jobs.fill-cells.omit-empty.toon" },
    .{ "jobs", "jobs.json", &[_][]const u8{ "--tabular-nulls", "drop_null_columns", "--omit-empty-slices" }, "jobs.drop-null-columns.omit-empty.toon" },
    .{ "issues", "issues.json", &[_][]const u8{ "--delimiter", "pipe", "--indent", "4" }, "issues.pipe.toon" },
    .{ "order", "order.json", &[_][]const u8{ "--delimiter", "tab" }, "order.tab.toon" },
};

/// Inputs that `check` must reject: type name, then the case file's base name.
const example_rejections = .{
    .{ "review", "review.unknown-key" },
    .{ "review", "review.bad-enum" },
    .{ "review", "review.missing-key" },
    .{ "drawing", "drawing.unknown-tag" },
    .{ "order", "order.out-of-range" },
    .{ "order", "order.wrong-length" },
    .{ "order", "order.truncated" },
};

fn addSuiteRun(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    codec_mod: *std.Build.Module,
    fixtures_mod: *std.Build.Module,
    cf_options: *std.Build.Step.Options,
    src_path: []const u8,
    needs_fixtures: bool,
    needs_opts: bool,
) *std.Build.Step.Run {
    const mod = b.createModule(.{
        .root_source_file = b.path(src_path),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("codec", codec_mod);
    if (needs_fixtures) mod.addImport("fixtures", fixtures_mod);
    if (needs_opts) mod.addOptions("build_options", cf_options);

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    if (needs_opts) run_tests.has_side_effects = true;
    return run_tests;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Public library module exported to downstream Zig packages.
    const codec_mod = b.addModule("codec", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const fixtures_mod = b.createModule(.{
        .root_source_file = b.path("fixtures/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const cf_options = b.addOptions();
    cf_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    cf_options.addOptionPath("codec_root", b.path("src/root.zig"));

    // `zig build test` runs all test suites + fixture tests under the requested optimize mode.
    const test_all = b.step("test", "Run all library and fixture test suites");

    const fix_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("fixtures/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_fix_tests = b.addRunArtifact(fix_tests);
    const fix_step = b.step("test-fixtures", "Run fixture generator self-tests");
    fix_step.dependOn(&run_fix_tests.step);
    test_all.dependOn(&run_fix_tests.step);

    // Tests written inside src/*.zig only run when the library module itself is the test root.
    const run_src_tests = b.addRunArtifact(b.addTest(.{ .root_module = codec_mod }));
    const src_step = b.step("test-src", "Run the tests written inside src/*.zig");
    src_step.dependOn(&run_src_tests.step);
    test_all.dependOn(&run_src_tests.step);

    inline for (test_suites) |suite| {
        const step_name, const desc, const src_path, const needs_fixtures, const needs_opts = suite;
        const run_tests = addSuiteRun(
            b,
            target,
            optimize,
            codec_mod,
            fixtures_mod,
            cf_options,
            src_path,
            needs_fixtures,
            needs_opts,
        );
        const step = b.step(step_name, desc);
        step.dependOn(&run_tests.step);
        test_all.dependOn(&run_tests.step);
    }

    // `zig build check` runs all test suites and fixture tests in both Debug and ReleaseSafe.
    const check_step = b.step("check", "Run all test and fixture suites in Debug and ReleaseSafe");
    inline for (.{ std.builtin.OptimizeMode.Debug, std.builtin.OptimizeMode.ReleaseSafe }) |mode| {
        const mode_codec_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = mode,
        });
        const mode_fixtures_mod = b.createModule(.{
            .root_source_file = b.path("fixtures/root.zig"),
            .target = target,
            .optimize = mode,
        });

        const mode_fix_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("fixtures/tests.zig"),
                .target = target,
                .optimize = mode,
            }),
        });
        check_step.dependOn(&b.addRunArtifact(mode_fix_tests).step);
        check_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mode_codec_mod })).step);

        inline for (test_suites) |suite| {
            _, _, const src_path, const needs_fixtures, const needs_opts = suite;
            const run_tests = addSuiteRun(
                b,
                target,
                mode,
                mode_codec_mod,
                mode_fixtures_mod,
                cf_options,
                src_path,
                needs_fixtures,
                needs_opts,
            );
            check_step.dependOn(&run_tests.step);
        }
    }

    // `zig build fuzz` runs randomized fuzz, adversarial, and Map suites in ReleaseSafe.
    const fuzz_step = b.step("fuzz", "Run randomized stability, adversarial, and Map suites in ReleaseSafe");
    {
        const rs_codec_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        });
        const rs_fixtures_mod = b.createModule(.{
            .root_source_file = b.path("fixtures/root.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        });

        inline for (.{
            .{ "tests/fuzz.zig", true },
            .{ "tests/adversarial.zig", true },
            .{ "tests/map.zig", false },
        }) |entry| {
            const src_path, const needs_fixtures = entry;
            const run_tests = addSuiteRun(
                b,
                target,
                .ReleaseSafe,
                rs_codec_mod,
                rs_fixtures_mod,
                cf_options,
                src_path,
                needs_fixtures,
                false,
            );
            fuzz_step.dependOn(&run_tests.step);
        }
    }

    // `zig build example -- <command> ...` runs the example CLI (examples/cli.zig).
    const example_mod = b.createModule(.{
        .root_source_file = b.path("examples/cli.zig"),
        .target = target,
        .optimize = optimize,
    });
    example_mod.addImport("codec", codec_mod);
    example_mod.addImport("fixtures", fixtures_mod);
    const example_exe = b.addExecutable(.{
        .name = "codec-example",
        .root_module = example_mod,
    });
    const run_example = b.addRunArtifact(example_exe);
    run_example.addPassthruArgs();
    const example_step = b.step("example", "Run the example CLI: zig build example -- <command> [arguments]");
    example_step.dependOn(&run_example.step);

    // `zig build examples` runs the example CLI over every file in examples/cases and compares
    // what it prints with the recorded output next to the input.
    const examples_step = b.step("examples", "Run the example CLI over examples/cases and compare its output");
    inline for (example_types) |name| {
        // Zig type -> JSON Schema.
        const schema = b.addRunArtifact(example_exe);
        schema.addArgs(&.{ "schema", name });
        schema.expectStdOutEqual(@embedFile("examples/cases/" ++ name ++ ".schema.json"));
        examples_step.dependOn(&schema.step);

        // Hand-written JSON -> Zig value -> canonical JSON.
        const convert = b.addRunArtifact(example_exe);
        convert.addArgs(&.{ "convert", name });
        convert.addFileArg(b.path("examples/cases/" ++ name ++ ".json"));
        convert.expectStdOutEqual(@embedFile("examples/cases/" ++ name ++ ".canonical.json"));
        examples_step.dependOn(&convert.step);

        // Canonical JSON converts to itself.
        const again = b.addRunArtifact(example_exe);
        again.addArgs(&.{ "convert", name });
        again.addFileArg(b.path("examples/cases/" ++ name ++ ".canonical.json"));
        again.expectStdOutEqual(@embedFile("examples/cases/" ++ name ++ ".canonical.json"));
        examples_step.dependOn(&again.step);

        // Hand-written JSON -> Zig value -> TOON.
        const toon = b.addRunArtifact(example_exe);
        toon.addArgs(&.{ "toon", name });
        toon.addFileArg(b.path("examples/cases/" ++ name ++ ".json"));
        toon.expectStdOutEqual(@embedFile("examples/cases/" ++ name ++ ".toon"));
        examples_step.dependOn(&toon.step);
    }
    inline for (example_toon_cases) |case| {
        // Other inputs and options: list form where a table does not fit, tab and pipe
        // delimiters, wider indentation.
        const type_name, const input, const options, const expected = case;
        const toon = b.addRunArtifact(example_exe);
        toon.addArgs(&.{ "toon", type_name });
        toon.addFileArg(b.path("examples/cases/" ++ input));
        toon.addArgs(options);
        toon.expectStdOutEqual(@embedFile("examples/cases/" ++ expected));
        examples_step.dependOn(&toon.step);
    }
    {
        const keywords = b.addRunArtifact(example_exe);
        keywords.addArgs(&.{ "schema", "order", "--keywords" });
        keywords.expectStdOutEqual(@embedFile("examples/cases/order.keywords.schema.json"));
        examples_step.dependOn(&keywords.step);
    }
    inline for (example_rejections) |case| {
        // JSON that does not fit the type -> reason, byte offset and path.
        const type_name, const file = case;
        const check = b.addRunArtifact(example_exe);
        check.addArgs(&.{ "check", type_name });
        check.addFileArg(b.path("examples/cases/" ++ file ++ ".json"));
        check.expectExitCode(1);
        check.expectStdOutEqual("");
        check.expectStdErrEqual(@embedFile("examples/cases/" ++ file ++ ".error.txt"));
        examples_step.dependOn(&check.step);
    }
    test_all.dependOn(examples_step);
    check_step.dependOn(examples_step);

    // `zig build example-live-<provider>` sends the example schemas to a real model and decodes
    // its replies (examples/live.sh). Needs that provider's CLI, signed in; not part of `test`.
    inline for (.{ "codex", "claude", "gemini" }) |provider| {
        const live = b.addSystemCommand(&.{ "sh", "examples/live.sh", provider });
        live.addArtifactArg(example_exe);
        live.has_side_effects = true;
        const live_step = b.step("example-live-" ++ provider, "Send the example schemas to " ++ provider ++ " and decode its replies");
        live_step.dependOn(&live.step);
    }

    // `zig build prove` checks the codec against a third-party JSON Schema validator, Python's
    // JSON parser and JSONTestSuite (examples/prove.py). Needs `uv` and network access for the
    // first run. The CLI is built ReleaseSafe so every safety check stays on.
    {
        const safe_codec = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = .ReleaseSafe });
        const safe_fixtures = b.createModule(.{ .root_source_file = b.path("fixtures/root.zig"), .target = target, .optimize = .ReleaseSafe });
        const safe_mod = b.createModule(.{ .root_source_file = b.path("examples/cli.zig"), .target = target, .optimize = .ReleaseSafe });
        safe_mod.addImport("codec", safe_codec);
        safe_mod.addImport("fixtures", safe_fixtures);
        const safe_exe = b.addExecutable(.{ .name = "codec-example-safe", .root_module = safe_mod });
        const prove = b.addSystemCommand(&.{ "uv", "run", "--quiet", "--with", "jsonschema==4.26.0", "examples/prove.py" });
        prove.addArtifactArg(safe_exe);
        prove.addPassthruArgs();
        prove.has_side_effects = true;
        const prove_step = b.step("prove", "Check the codec against an independent validator, parser and JSONTestSuite");
        prove_step.dependOn(&prove.step);
    }

    // `zig build bench` runs the standalone 5-workload TSV benchmark.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/bench.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_mod.addImport("codec", codec_mod);
    bench_mod.addImport("fixtures", fixtures_mod);
    const bench_exe = b.addExecutable(.{
        .name = "bench",
        .root_module = bench_mod,
    });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run standalone codec benchmark suite");
    bench_step.dependOn(&run_bench.step);

    // `zig build bench-compare [-Dlalinsky=/path/to/src/json.zig]` compares against lalinsky/json.zig and std.json.
    const lalinsky_path = b.option(
        []const u8,
        "lalinsky",
        "Path to lalinsky/json.zig src/json.zig for head-to-head comparison",
    );
    const compare_opts = b.addOptions();
    compare_opts.addOption(bool, "has_lalinsky", lalinsky_path != null);

    const compare_mod = b.createModule(.{
        .root_source_file = b.path("bench/bench_compare.zig"),
        .target = target,
        .optimize = optimize,
    });
    compare_mod.addImport("codec", codec_mod);
    compare_mod.addImport("fixtures", fixtures_mod);
    compare_mod.addOptions("build_options", compare_opts);
    if (lalinsky_path) |lp| {
        const lalinsky_mod = b.createModule(.{
            .root_source_file = .{ .cwd_relative = lp },
            .target = target,
            .optimize = optimize,
        });
        compare_mod.addImport("lalinsky", lalinsky_mod);
    }

    const compare_exe = b.addExecutable(.{
        .name = "bench-compare",
        .root_module = compare_mod,
    });
    const run_compare = b.addRunArtifact(compare_exe);
    run_compare.addPassthruArgs();
    const compare_step = b.step("bench-compare", "Compare throughput and allocations vs lalinsky/json.zig and std.json");
    compare_step.dependOn(&run_compare.step);
}
