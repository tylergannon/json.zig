//! Example CLI for json.zig. It is the library's proof of work: every command runs the public
//! API on real input and prints what a caller would get.
//!
//!   json-example types
//!   json-example schema  <type> [--keywords]
//!   json-example check   <type> [file]
//!   json-example convert <type> [file]
//!   json-example batch   <type>
//!   json-example generate <type> <count> <seed>
//!
//! `check` and `convert` read `file`, or standard input when no file is given.
const std = @import("std");
const json = @import("json");
const fixtures = @import("fixtures");
const types = @import("types.zig");

const usage =
    \\usage: json-example <command> [arguments]
    \\
    \\  types                        List the example types.
    \\  schema  <type> [--keywords]  Write the JSON Schema for a type. --keywords also emits
    \\                               minimum/maximum, minItems and maxItems.
    \\  check   <type> [file]        Validate JSON against a type. Prints "ok", or the reason,
    \\                               byte offset and path of the first error.
    \\  convert <type> [file]        Decode JSON into the Zig type and write it back in
    \\                               canonical form: minified, declared field order.
    \\  batch   <type>               Read one JSON document per line from standard input. For
    \\                               each, print "ok<TAB>canonical JSON" or "invalid<TAB>reason".
    \\  generate <type> <count> <seed>
    \\                               Encode <count> random values of a type, one per line.
    \\
    \\check and convert read standard input when no file is given.
    \\Exit status: 0 success, 1 the JSON does not fit the type, 2 bad usage or unreadable input.
    \\
;

const Command = enum { schema, check, convert, batch, generate };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &stdout.interface;
    var err_buf: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &err_buf);
    const err = &stderr.interface;

    const args = try init.minimal.args.toSlice(arena);
    const status = run(arena, io, args[@min(args.len, 1)..], out, err) catch |e| blk: {
        try err.print("error: {t}\n", .{e});
        break :blk 2;
    };
    try out.flush();
    try err.flush();
    std.process.exit(status);
}

fn run(arena: std.mem.Allocator, io: std.Io, args: []const [:0]const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    if (args.len == 0) {
        try err.writeAll(usage);
        return 2;
    }
    if (std.mem.eql(u8, args[0], "types")) {
        inline for (types.all) |entry| {
            try out.print("{s}\t{s}\n", .{ entry.name, if (entry.portable) "portable" else "not portable" });
        }
        return 0;
    }
    const command = std.meta.stringToEnum(Command, args[0]) orelse {
        try err.print("error: unknown command '{s}'\n\n{s}", .{ args[0], usage });
        return 2;
    };
    if (args.len < 2) {
        try err.print("error: '{s}' needs a type\n\n{s}", .{ args[0], usage });
        return 2;
    }
    inline for (types.all) |entry| {
        if (std.mem.eql(u8, args[1], entry.name)) {
            return runTyped(entry.Type, command, arena, io, args[2..], out, err);
        }
    }
    try err.print("error: unknown type '{s}'; run 'json-example types'\n", .{args[1]});
    return 2;
}

fn runTyped(comptime T: type, command: Command, arena: std.mem.Allocator, io: std.Io, rest: []const [:0]const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const C = json.Codec(T);

    if (command == .schema) {
        const keywords = rest.len > 0 and std.mem.eql(u8, rest[0], "--keywords");
        try C.writeSchema(out, .{
            .emit_integer_bounds = keywords,
            .emit_array_lengths = keywords,
            .emit_max_items = keywords,
        });
        try out.writeByte('\n');
        return 0;
    }

    if (command == .batch) return runBatch(T, arena, io, out);
    if (command == .generate) {
        if (rest.len < 2) {
            try err.writeAll("error: generate needs <count> <seed>\n");
            return 2;
        }
        return runGenerate(T, arena, try std.fmt.parseInt(usize, rest[0], 10), try std.fmt.parseInt(u64, rest[1], 10), out);
    }

    const input = if (rest.len > 0)
        try std.Io.Dir.cwd().readFileAlloc(io, rest[0], arena, .unlimited)
    else blk: {
        var in_buf: [4096]u8 = undefined;
        var stdin = std.Io.File.stdin().readerStreaming(io, &in_buf);
        break :blk try stdin.interface.allocRemaining(arena, .unlimited);
    };

    // The decoded value lives in `arena`, which the process frees on exit. The workspace is
    // scratch space for decoding; an expandable one works for every type, recursive ones too.
    var workspace = json.ExpandableWorkspace(usize).init(arena);
    defer workspace.deinit();
    var segments: [32]json.Segment = undefined;
    var diagnostic: json.Diagnostic = .{ .storage = &segments };

    const value = C.decodeWithWorkspace(arena, &workspace, input, &diagnostic) catch |e| {
        switch (e) {
            // Resource errors are about limits, not about a place in the input.
            error.OutOfMemory, error.PlanFull, error.DepthLimit, error.ProbeLimit, error.SizeOverflow, error.Inconsistent => {
                try err.print("invalid: {t}\n", .{e});
            },
            else => {
                try err.print("invalid: {t} at byte {d}, path ", .{ diagnostic.reason, diagnostic.offset });
                try writePath(err, diagnostic.path);
                try err.writeByte('\n');
            },
        }
        return 1;
    };

    switch (command) {
        .check => try out.writeAll("ok\n"),
        .convert => {
            try C.encode(out, value);
            try out.writeByte('\n');
        },
        .schema, .batch, .generate => unreachable,
    }
    return 0;
}

fn runBatch(comptime T: type, gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer) !u8 {
    const C = json.Codec(T);
    var in_buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &in_buf);
    const all_input = try stdin.interface.allocRemaining(gpa, .unlimited);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var workspace = json.ExpandableWorkspace(usize).init(gpa);
    defer workspace.deinit();

    var lines = std.mem.splitScalar(u8, all_input, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        _ = arena.reset(.retain_capacity);
        if (C.decodeWithWorkspace(arena.allocator(), &workspace, line, null)) |value| {
            try out.writeAll("ok\t");
            try C.encode(out, value);
            try out.writeByte('\n');
        } else |e| {
            try out.print("invalid\t{t}\n", .{e});
        }
    }
    return 0;
}

fn runGenerate(comptime T: type, gpa: std.mem.Allocator, count: usize, seed: u64, out: *std.Io.Writer) !u8 {
    if (comptime containsMap(T)) return error.GenerateDoesNotSupportMaps;
    const C = json.Codec(T);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..count) |i| {
        _ = arena.reset(.retain_capacity);
        const value = try fixtures.generate(T, arena.allocator(), .{
            .seed = seed +% i,
            .escapes = i % 2 == 1,
            .edge_values = i % 3 == 2,
            .max_array_length = 6,
            .max_nodes = 200,
        });
        try C.encode(out, value);
        try out.writeByte('\n');
    }
    return 0;
}

/// The fixture generator has no notion of `json.Map`.
fn containsMap(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| blk: {
            if (@hasDecl(T, "__codec_map_marker")) break :blk true;
            for (s.field_types) |F| if (F != T and containsMapShallow(F, T)) break :blk true;
            break :blk false;
        },
        else => containsMapShallow(T, void),
    };
}

fn containsMapShallow(comptime F: type, comptime Parent: type) bool {
    return switch (@typeInfo(F)) {
        .optional => |o| containsMapShallow(o.child, Parent),
        .array => |a| containsMapShallow(a.child, Parent),
        .pointer => |p| p.child != Parent and containsMapShallow(p.child, Parent),
        .@"struct" => F != Parent and @hasDecl(F, "__codec_map_marker"),
        else => false,
    };
}

fn writePath(w: *std.Io.Writer, path: []const json.Segment) !void {
    if (path.len == 0) return w.writeAll("(root)");
    for (path) |segment| switch (segment) {
        .field => |name| try w.print(".{s}", .{name}),
        .index => |i| try w.print("[{d}]", .{i}),
    };
}
