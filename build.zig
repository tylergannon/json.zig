const std = @import("std");

const test_suites = .{
    .{ "test-unit", "Run unit and contract tests", "tests/main.zig", true, false },
    .{ "test-map", "Run Map(V) unit, encode-bounds, UAF, and adversarial tests", "tests/map.zig", false, false },
    .{ "test-compile-fail", "Run compile-fail contract tests", "tests/compile_fail.zig", false, true },
    .{ "test-fuzz", "Run randomized round-trip stability tests", "tests/fuzz.zig", true, false },
    .{ "test-adversarial", "Run invalid and adversarial input tests", "tests/adversarial.zig", true, false },
};

fn addSuiteRun(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    json_mod: *std.Build.Module,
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
    mod.addImport("json", json_mod);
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
    const json_mod = b.addModule("json", .{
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
    cf_options.addOptionPath("json_root", b.path("src/root.zig"));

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

    inline for (test_suites) |suite| {
        const step_name, const desc, const src_path, const needs_fixtures, const needs_opts = suite;
        const run_tests = addSuiteRun(
            b,
            target,
            optimize,
            json_mod,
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
        const mode_json_mod = b.createModule(.{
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

        inline for (test_suites) |suite| {
            _, _, const src_path, const needs_fixtures, const needs_opts = suite;
            const run_tests = addSuiteRun(
                b,
                target,
                mode,
                mode_json_mod,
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
        const rs_json_mod = b.createModule(.{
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
                rs_json_mod,
                rs_fixtures_mod,
                cf_options,
                src_path,
                needs_fixtures,
                false,
            );
            fuzz_step.dependOn(&run_tests.step);
        }
    }

    // `zig build bench` runs the standalone 5-workload TSV benchmark.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/bench.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_mod.addImport("json", json_mod);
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
    compare_mod.addImport("json", json_mod);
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
