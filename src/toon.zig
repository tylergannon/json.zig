//! TOON encoder (Token-Oriented Object Notation, specification 4.4). Encode only.
//!
//! A value is written as the TOON form of the JSON document `Json(T).encode` writes for it:
//! the same keys in the same order, the same nulls and omitted fields, the same union
//! discriminators. TOON picks its layout from the shape of the data (spec §9), so the encoder
//! does too: an array of same-shaped objects becomes a table, an object of same-shaped objects
//! a keyed table, an array of primitives one line. Where the Zig type settles the shape, the
//! choice is made at compile time; where it does not (optional structs, unions, maps), the
//! values are compared first.
//!
//! `encode` checks the whole value before it writes anything, so an error leaves the writer
//! untouched unless the writer itself fails.
const std = @import("std");
const diag = @import("diag.zig");
const meta = @import("meta.zig");
const zmij = @import("zmij.zig");

const Writer = std.Io.Writer;
const WriterError = Writer.Error;

/// The TOON specification this encoder follows.
pub const spec_version = "4.4";

pub const Error = diag.EncodeError;

pub const Delimiter = enum {
    comma,
    tab,
    pipe,

    fn byte(self: Delimiter) u8 {
        return switch (self) {
            .comma => ',',
            .tab => '\t',
            .pipe => '|',
        };
    }
};

pub const Options = struct {
    /// Separates table cells and inline array values, and is declared in every header.
    delimiter: Delimiter = .comma,
    /// Spaces per nesting level. Must be at least 1.
    indent: u8 = 2,
    /// Write a null field that is not required as `null` instead of leaving it out, as if the
    /// field were required. Rows then keep the same keys whether or not an optional value is
    /// set, so a list of such structs stays a table. The output is no longer the TOON form of
    /// the JSON `Json(T).encode` writes: it has the extra `null` entries.
    absent_as_null: bool = false,
};

pub fn encode(comptime T: type, writer: *Writer, value: *const T, options: Options) Error!void {
    std.debug.assert(options.indent >= 1);
    try validate(T, value, 0);
    var emitter: Emitter = .{ .w = writer, .delim = options.delimiter.byte(), .indent = options.indent, .fill = options.absent_as_null };
    try emitter.root(T, value);
}

// --- what a value is in the JSON data model ----------------------------------------------

const Kind = enum { primitive, object, array };

fn isPrimitiveType(comptime T: type) bool {
    if (meta.isText(T)) return true;
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum" => true,
        else => false,
    };
}

/// The kind every value of `T` has, or null when it depends on the value: an optional struct,
/// union, map, slice or array is a primitive when null.
fn staticKind(comptime T: type) ?Kind {
    if (isPrimitiveType(T)) return .primitive;
    return switch (@typeInfo(T)) {
        .optional => |o| if (isPrimitiveType(o.child)) .primitive else null,
        .pointer, .array => .array,
        .@"struct", .@"union" => .object,
        else => unreachable,
    };
}

fn kindOf(comptime T: type, v: *const T) Kind {
    if (comptime staticKind(T)) |k| return k;
    const Child = @typeInfo(T).optional.child;
    return if (v.*) |*p| kindOf(Child, p) else .primitive;
}

fn Bare(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

/// Strips the optional from a value known not to be null.
fn bare(comptime T: type, v: *const T) *const Bare(T) {
    return if (comptime @typeInfo(T) == .optional) &v.*.? else v;
}

fn isPlainStruct(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and !meta.isMap(T);
}

/// Visits the entries of an object value in the order `Json(T).encode` writes them, calling
/// `ctx.entry(key, ChildType, child_pointer)`. A null field that is not required is skipped,
/// as it is in JSON, unless `fill` is set (`Options.absent_as_null`), when it is visited as a
/// null. Stops early, returning false, when `entry` returns false.
fn forEach(comptime T: type, v: *const T, fill: bool, ctx: anytype) WriterError!bool {
    comptime @setEvalBranchQuota(2_000_000);
    switch (@typeInfo(T)) {
        .optional => |o| return forEach(o.child, &v.*.?, fill, ctx),
        .@"struct" => |s| {
            if (comptime meta.isMap(T)) {
                for (v.entries) |*e| {
                    if (!try ctx.entry(e.key, T.Value, &e.value)) return false;
                }
                return true;
            }
            const sm = comptime meta.structMeta(T);
            inline for (s.field_names, s.field_types, 0..) |name, F, i| {
                if (comptime sm.fields[i].required) {
                    if (!try ctx.entry(name, F, &@field(v.*, name))) return false;
                } else if (fill) {
                    if (!try ctx.entry(name, F, &@field(v.*, name))) return false;
                } else if (@field(v.*, name)) |*p| {
                    if (!try ctx.entry(name, @typeInfo(F).optional.child, p)) return false;
                }
            }
            return true;
        },
        .@"union" => {
            const um = comptime meta.unionMeta(T);
            switch (v.*) {
                inline else => |*payload, tag| {
                    const tag_name: []const u8 = @tagName(tag);
                    if (!try ctx.entry(um.discriminator, []const u8, &tag_name)) return false;
                    return forEach(@TypeOf(payload.*), payload, fill, ctx);
                },
            }
        },
        // Reached only through code compiled for an optional slice or array, never run.
        else => unreachable,
    }
}

const Counter = struct {
    n: usize = 0,

    fn entry(self: *Counter, _: []const u8, comptime C: type, _: *const C) WriterError!bool {
        self.n += 1;
        return true;
    }
};

fn count(comptime T: type, v: *const T, fill: bool) usize {
    var counter: Counter = .{};
    _ = forEach(T, v, fill, &counter) catch unreachable;
    return counter.n;
}

// --- shape: which values can share a table -----------------------------------------------

/// True when any two values of `T` can be rows of one table: a struct with at least one field,
/// no omittable field, and only primitive or likewise-fixed struct columns.
fn staticRow(comptime T: type) bool {
    comptime {
        @setEvalBranchQuota(2_000_000);
        if (!isPlainStruct(T)) return false;
        const s = @typeInfo(T).@"struct";
        if (s.field_names.len == 0) return false;
        const sm = meta.structMeta(T);
        for (s.field_types, 0..) |F, i| {
            if (!sm.fields[i].required) return false;
            const k = staticKind(F) orelse return false;
            switch (k) {
                .primitive => {},
                .array => return false,
                .object => if (!staticRow(F)) return false,
            }
        }
        return true;
    }
}

/// Spec §9.3: `a` and `b` are both primitives, or both non-empty objects with the same keys
/// whose values conform pairwise. Arrays and empty objects never conform. Calling it with
/// `b == a` tells whether a value can be a table row at all.
fn conforms(comptime A: type, a: *const A, comptime B: type, b: *const B, fill: bool) WriterError!bool {
    const sa = comptime staticKind(A);
    const sb = comptime staticKind(B);
    if (comptime sa != null and sb != null) {
        if (comptime sa.? != sb.?) return false;
        if (comptime sa.? == .primitive) return true;
        if (comptime sa.? == .array) return false;
    }
    if (comptime A == B and staticRow(A)) return true;

    const ka = kindOf(A, a);
    if (ka != kindOf(B, b)) return false;
    switch (ka) {
        .primitive => return true,
        .array => return false,
        .object => {
            const n = count(A, a, fill);
            if (n == 0 or n != count(B, b, fill)) return false;
            var ctx: ConformCtx(B) = .{ .b = b, .fill = fill };
            return forEach(A, a, fill, &ctx);
        },
    }
}

fn ConformCtx(comptime B: type) type {
    return struct {
        b: *const B,
        fill: bool,

        fn entry(self: *@This(), key: []const u8, comptime C: type, child: *const C) WriterError!bool {
            var match: MatchCtx(C) = .{ .key = key, .child = child, .fill = self.fill };
            _ = try forEach(B, self.b, self.fill, &match);
            return match.ok;
        }
    };
}

fn MatchCtx(comptime C: type) type {
    return struct {
        key: []const u8,
        child: *const C,
        fill: bool,
        ok: bool = false,

        fn entry(self: *@This(), key: []const u8, comptime D: type, other: *const D) WriterError!bool {
            if (!std.mem.eql(u8, self.key, key)) return true;
            self.ok = try conforms(C, self.child, D, other, self.fill);
            return false;
        }
    };
}

fn allPrimitive(comptime E: type, items: []const E) bool {
    if (comptime staticKind(E)) |k| return k == .primitive;
    for (items) |*item| {
        if (kindOf(E, item) != .primitive) return false;
    }
    return true;
}

/// Spec §9.3 tabular detection for a non-empty array.
fn isTable(comptime E: type, items: []const E, fill: bool) WriterError!bool {
    if (comptime staticKind(E)) |k| {
        if (comptime k != .object) return false;
    }
    if (comptime staticRow(E)) return true;
    for (items) |*item| {
        if (!try conforms(E, &items[0], E, item, fill)) return false;
    }
    return true;
}

/// False when no value of `T` can take the keyed tabular form of spec §9.5, which needs every
/// entry value to be an object.
fn maybeKeyed(comptime T: type) bool {
    comptime {
        @setEvalBranchQuota(2_000_000);
        switch (@typeInfo(T)) {
            .optional => |o| return maybeKeyed(o.child),
            .@"union" => return false, // the discriminator is a string
            .@"struct" => |s| {
                if (meta.isMap(T)) {
                    const k = staticKind(T.Value) orelse return true;
                    return k == .object;
                }
                if (s.field_names.len < 2) return false;
                const sm = meta.structMeta(T);
                for (s.field_types, 0..) |F, i| {
                    const k = staticKind(F) orelse continue;
                    if (sm.fields[i].required and k != .object) return false;
                }
                return true;
            },
            else => return false,
        }
    }
}

/// Spec §9.5 keyed tabular detection: at least two entries, every one an object conforming to
/// the first.
fn isKeyed(comptime T: type, v: *const T, fill: bool) WriterError!bool {
    if (comptime !maybeKeyed(T)) return false;
    if (count(T, v, fill) < 2) return false;
    var ctx: KeyedCtx(T) = .{ .v = v, .fill = fill };
    return forEach(T, v, fill, &ctx);
}

fn KeyedCtx(comptime T: type) type {
    return struct {
        v: *const T,
        fill: bool,

        fn entry(self: *@This(), _: []const u8, comptime C: type, child: *const C) WriterError!bool {
            // Two primitives conform to each other, but a keyed table needs rows: scalars, or
            // optional structs that are all null, are ordinary `key: value` lines.
            if (kindOf(C, child) != .object) return false;
            var first: FirstConformsCtx(C) = .{ .child = child, .fill = self.fill };
            _ = try forEach(T, self.v, self.fill, &first);
            return first.ok;
        }
    };
}

fn FirstConformsCtx(comptime C: type) type {
    return struct {
        child: *const C,
        fill: bool,
        ok: bool = false,

        fn entry(self: *@This(), _: []const u8, comptime D: type, first: *const D) WriterError!bool {
            self.ok = try conforms(D, first, C, self.child, self.fill);
            return false;
        }
    };
}

// --- checks made before anything is written ------------------------------------------------

/// Applies the limits `Json(T).encode` applies: finite floats, well-formed UTF-8, nesting no
/// deeper than `diag.max_depth`, and map size and key uniqueness.
fn validate(comptime T: type, v: *const T, depth: usize) Error!void {
    comptime @setEvalBranchQuota(2_000_000);
    if (comptime meta.isText(T)) {
        if (!std.unicode.utf8ValidateSlice(v.*)) return error.InvalidText;
        return;
    }
    switch (@typeInfo(T)) {
        .bool, .int, .@"enum" => {},
        .float => if (!std.math.isFinite(v.*)) return error.NonFinite,
        .optional => |o| if (v.*) |*p| try validate(o.child, p, depth),
        .pointer => |p| {
            if (depth >= diag.max_depth) return error.DepthLimit;
            if (comptime needsValidation(p.child)) {
                for (v.*) |*item| try validate(p.child, item, depth + 1);
            }
        },
        .array => |a| {
            if (depth >= diag.max_depth) return error.DepthLimit;
            if (comptime needsValidation(a.child)) {
                for (v) |*item| try validate(a.child, item, depth + 1);
            }
        },
        .@"struct" => |s| {
            if (depth >= diag.max_depth) return error.DepthLimit;
            if (comptime meta.isMap(T)) {
                if (v.entries.len > T.max_entries) return error.MaxItemsExceeded;
                for (v.entries, 0..) |*e, i| {
                    if (!std.unicode.utf8ValidateSlice(e.key)) return error.InvalidText;
                    for (v.entries[0..i]) |prev| {
                        if (std.mem.eql(u8, prev.key, e.key)) return error.DuplicateKey;
                    }
                    try validate(T.Value, &e.value, depth + 1);
                }
                return;
            }
            inline for (s.field_names, s.field_types) |name, F| {
                try validate(F, &@field(v.*, name), depth + 1);
            }
        },
        .@"union" => {
            if (depth >= diag.max_depth) return error.DepthLimit;
            switch (v.*) {
                inline else => |*payload| {
                    const P = @TypeOf(payload.*);
                    inline for (@typeInfo(P).@"struct".field_names, @typeInfo(P).@"struct".field_types) |name, F| {
                        try validate(F, &@field(payload.*, name), depth + 1);
                    }
                },
            }
        },
        else => unreachable,
    }
}

fn needsValidation(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool, .int, .@"enum" => false,
        .optional => |o| needsValidation(o.child),
        else => true,
    };
}

// --- writing ---------------------------------------------------------------------------------

const Position = enum { field, root, item };

const Emitter = struct {
    w: *Writer,
    delim: u8,
    indent: usize,
    /// `Options.absent_as_null`.
    fill: bool,
    /// Nothing written yet: the first line gets no newline before it, and the last none after.
    fresh: bool = true,

    fn line(self: *Emitter, depth: usize) WriterError!void {
        if (!self.fresh) try self.w.writeByte('\n');
        self.fresh = false;
        try self.w.splatByteAll(' ', depth * self.indent);
    }

    fn root(self: *Emitter, comptime T: type, v: *const T) WriterError!void {
        switch (kindOf(T, v)) {
            .primitive => try self.primitive(T, v, true),
            .array => {
                self.fresh = false;
                try self.array(null, Bare(T), bare(T, v), 0, .root);
            },
            .object => {
                if (try isKeyed(T, v, self.fill)) {
                    self.fresh = false;
                    try self.keyedTable(null, T, v, 0);
                } else {
                    var ctx: FieldsCtx = .{ .e = self, .depth = 0 };
                    _ = try forEach(T, v, self.fill, &ctx);
                }
            },
        }
    }

    /// One `key: value` field of an object whose fields stand at `depth`. `started` means the
    /// caller has already begun the line (the first field of a list item).
    fn field(self: *Emitter, name: []const u8, comptime C: type, child: *const C, depth: usize, started: bool) WriterError!void {
        if (!started) try self.line(depth);
        switch (kindOf(C, child)) {
            .primitive => {
                try self.key(name);
                try self.w.writeAll(": ");
                try self.primitive(C, child, false);
            },
            .array => try self.array(name, Bare(C), bare(C, child), depth, .field),
            .object => {
                if (try isKeyed(C, child, self.fill)) return self.keyedTable(name, C, child, depth);
                try self.key(name);
                try self.w.writeByte(':');
                var ctx: FieldsCtx = .{ .e = self, .depth = depth + 1 };
                _ = try forEach(C, child, self.fill, &ctx);
            },
        }
    }

    const FieldsCtx = struct {
        e: *Emitter,
        depth: usize,

        fn entry(self: *FieldsCtx, name: []const u8, comptime C: type, child: *const C) WriterError!bool {
            try self.e.field(name, C, child, self.depth, false);
            return true;
        }
    };

    /// An array whose header line the caller has begun at `depth`; its content goes one deeper.
    fn array(self: *Emitter, name: ?[]const u8, comptime T: type, v: *const T, depth: usize, position: Position) WriterError!void {
        const E = switch (@typeInfo(T)) {
            .pointer => |p| p.child,
            .array => |a| a.child,
            else => unreachable,
        };
        const items: []const E = if (comptime @typeInfo(T) == .array) v else v.*;

        if (items.len == 0) {
            switch (position) {
                .field => {
                    try self.key(name.?);
                    try self.w.writeAll(": []");
                },
                .root => try self.w.writeAll("[]"),
                .item => {
                    try self.bracket(0, false);
                    try self.w.writeByte(':');
                },
            }
            return;
        }

        if (name) |n| try self.key(n);
        if (allPrimitive(E, items)) {
            try self.bracket(items.len, false);
            try self.w.writeAll(": ");
            for (items, 0..) |*item, i| {
                if (i != 0) try self.w.writeByte(self.delim);
                try self.primitive(E, item, false);
            }
        } else if (position != .item and try isTable(E, items, self.fill)) {
            try self.bracket(items.len, false);
            try self.fieldList(E, &items[0]);
            try self.w.writeByte(':');
            for (items) |*item| {
                try self.line(depth + 1);
                var first_cell = true;
                try self.cells(E, &items[0], E, item, &first_cell);
            }
        } else {
            try self.bracket(items.len, false);
            try self.w.writeByte(':');
            for (items) |*item| {
                try self.line(depth + 1);
                try self.w.writeByte('-');
                try self.listItem(E, item, depth + 1);
            }
        }
    }

    /// The rest of a list item line after its `-`, at item depth `depth`.
    fn listItem(self: *Emitter, comptime E: type, item: *const E, depth: usize) WriterError!void {
        switch (kindOf(E, item)) {
            .primitive => {
                try self.w.writeByte(' ');
                try self.primitive(E, item, false);
            },
            .array => {
                try self.w.writeByte(' ');
                try self.array(null, Bare(E), bare(E, item), depth, .item);
            },
            .object => {
                // An empty object is the bare `-`. Otherwise the first field shares the line
                // and stands one level deeper, where the other fields follow it (spec §10).
                var ctx: ItemCtx = .{ .e = self, .depth = depth + 1 };
                _ = try forEach(E, item, self.fill, &ctx);
            },
        }
    }

    const ItemCtx = struct {
        e: *Emitter,
        depth: usize,
        first: bool = true,

        fn entry(self: *ItemCtx, name: []const u8, comptime C: type, child: *const C) WriterError!bool {
            if (self.first) try self.e.w.writeByte(' ');
            try self.e.field(name, C, child, self.depth, self.first);
            self.first = false;
            return true;
        }
    };

    /// `[N]`, `[N|]`, or with `keyed` the `[N:]` of a keyed header.
    fn bracket(self: *Emitter, n: usize, keyed: bool) WriterError!void {
        try self.w.print("[{d}", .{n});
        if (keyed) try self.w.writeByte(':');
        if (self.delim != ',') try self.w.writeByte(self.delim);
        try self.w.writeByte(']');
    }

    /// `{a,b{c,d}}`: the keys of `first`, with a nested group for each object value.
    fn fieldList(self: *Emitter, comptime F: type, first: *const F) WriterError!void {
        try self.w.writeByte('{');
        var ctx: FieldListCtx = .{ .e = self };
        _ = try forEach(F, first, self.fill, &ctx);
        try self.w.writeByte('}');
    }

    const FieldListCtx = struct {
        e: *Emitter,
        first: bool = true,

        fn entry(self: *FieldListCtx, name: []const u8, comptime C: type, child: *const C) WriterError!bool {
            if (!self.first) try self.e.w.writeByte(self.e.delim);
            self.first = false;
            try self.e.key(name);
            if (kindOf(C, child) == .object) try self.e.fieldList(C, child);
            return true;
        }
    };

    /// The cells of one row: the leaf values of `row`, in the key order of `first`.
    fn cells(self: *Emitter, comptime F: type, first: *const F, comptime R: type, row: *const R, first_cell: *bool) WriterError!void {
        if (comptime F == R and isPlainStruct(F)) {
            // Same struct type, so the same keys in the same order: no lookup by name.
            const s = @typeInfo(F).@"struct";
            const sm = comptime meta.structMeta(F);
            inline for (s.field_names, s.field_types, 0..) |name, FieldType, i| {
                if (comptime sm.fields[i].required) {
                    try self.cell(FieldType, &@field(first.*, name), FieldType, &@field(row.*, name), first_cell);
                } else if (self.fill) {
                    try self.cell(FieldType, &@field(first.*, name), FieldType, &@field(row.*, name), first_cell);
                } else if (@field(row.*, name)) |*p| {
                    const C = @typeInfo(FieldType).optional.child;
                    try self.cell(C, &@field(first.*, name).?, C, p, first_cell);
                }
            }
            return;
        }
        var ctx: CellsCtx(R) = .{ .e = self, .row = row, .first_cell = first_cell };
        _ = try forEach(F, first, self.fill, &ctx);
    }

    fn cell(self: *Emitter, comptime C: type, first: *const C, comptime D: type, value: *const D, first_cell: *bool) WriterError!void {
        if (kindOf(D, value) == .object) return self.cells(C, first, D, value, first_cell);
        if (!first_cell.*) try self.w.writeByte(self.delim);
        first_cell.* = false;
        try self.primitive(D, value, false);
    }

    fn CellsCtx(comptime R: type) type {
        return struct {
            e: *Emitter,
            row: *const R,
            first_cell: *bool,

            fn entry(self: *@This(), name: []const u8, comptime C: type, first: *const C) WriterError!bool {
                var found: FoundCtx(C) = .{ .e = self.e, .name = name, .first = first, .first_cell = self.first_cell };
                _ = try forEach(R, self.row, self.e.fill, &found);
                return true;
            }
        };
    }

    fn FoundCtx(comptime C: type) type {
        return struct {
            e: *Emitter,
            name: []const u8,
            first: *const C,
            first_cell: *bool,

            fn entry(self: *@This(), name: []const u8, comptime D: type, value: *const D) WriterError!bool {
                if (!std.mem.eql(u8, self.name, name)) return true;
                try self.e.cell(C, self.first, D, value, self.first_cell);
                return false;
            }
        };
    }

    /// Spec §9.5: `key[N:]{fields}:` then one `entrykey: cells` row per entry.
    fn keyedTable(self: *Emitter, name: ?[]const u8, comptime T: type, v: *const T, depth: usize) WriterError!void {
        if (name) |n| try self.key(n);
        try self.bracket(count(T, v, self.fill), true);
        var header: KeyedHeaderCtx = .{ .e = self };
        _ = try forEach(T, v, self.fill, &header);
        try self.w.writeByte(':');
        var rows: KeyedRowsCtx(T) = .{ .e = self, .v = v, .depth = depth + 1 };
        _ = try forEach(T, v, self.fill, &rows);
    }

    const KeyedHeaderCtx = struct {
        e: *Emitter,

        fn entry(self: *KeyedHeaderCtx, _: []const u8, comptime C: type, first: *const C) WriterError!bool {
            try self.e.fieldList(C, first);
            return false;
        }
    };

    fn KeyedRowsCtx(comptime T: type) type {
        return struct {
            e: *Emitter,
            v: *const T,
            depth: usize,

            fn entry(self: *@This(), name: []const u8, comptime C: type, child: *const C) WriterError!bool {
                try self.e.line(self.depth);
                try self.e.key(name);
                try self.e.w.writeAll(": ");
                var row: KeyedRowCtx(C) = .{ .e = self.e, .row = child };
                _ = try forEach(T, self.v, self.e.fill, &row);
                return true;
            }
        };
    }

    fn KeyedRowCtx(comptime C: type) type {
        return struct {
            e: *Emitter,
            row: *const C,

            fn entry(self: *@This(), _: []const u8, comptime D: type, first: *const D) WriterError!bool {
                var first_cell = true;
                try self.e.cells(D, first, C, self.row, &first_cell);
                return false;
            }
        };
    }

    fn primitive(self: *Emitter, comptime T: type, v: *const T, is_root: bool) WriterError!void {
        if (comptime meta.isText(T)) return self.string(v.*, is_root);
        switch (@typeInfo(T)) {
            .bool => try self.w.writeAll(if (v.*) "true" else "false"),
            .int => try self.w.print("{d}", .{v.*}),
            .float => {
                var text: [zmij.min_buf_len]u8 = undefined;
                const n = zmij.formatFinite(T, &text, v.*);
                try writeNumber(self.w, text[0..n]);
            },
            .@"enum" => try self.string(@tagName(v.*), is_root),
            .optional => |o| {
                if (v.*) |*p| {
                    try self.primitive(o.child, p, is_root);
                } else {
                    try self.w.writeAll("null");
                }
            },
            else => unreachable,
        }
    }

    fn string(self: *Emitter, s: []const u8, is_root: bool) WriterError!void {
        if (needsQuotes(s, self.delim, is_root)) return writeQuoted(self.w, s);
        try self.w.writeAll(s);
    }

    /// Spec §7.3: a key is bare only when it matches `[A-Za-z_][A-Za-z0-9_.]*`.
    fn key(self: *Emitter, s: []const u8) WriterError!void {
        if (isBareKey(s)) return self.w.writeAll(s);
        try writeQuoted(self.w, s);
    }
};

fn isBareKey(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.')) return false;
    }
    return true;
}

/// Spec §7.2: the string values that must be quoted.
fn needsQuotes(s: []const u8, delim: u8, is_root: bool) bool {
    if (s.len == 0) return true;
    const head = s[0];
    const tail = s[s.len - 1];
    if (head == ' ' or head == '\t' or tail == ' ' or tail == '\t') return true;
    if (head == '-' or head == '#') return true;
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "null")) return true;
    if (isNumericLike(s)) return true;
    for (s) |c| {
        switch (c) {
            ':', '"', '\\', '[', ']', '{', '}' => return true,
            0...0x1f => return true,
            else => if (c == delim) return true,
        }
    }
    // A root primitive that starts with U+FEFF would read as a byte-order mark.
    if (is_root and std.mem.startsWith(u8, s, "\xef\xbb\xbf")) return true;
    return false;
}

/// `/^[+-]?[0-9]+(?:\.[0-9]+)?(?:e[+-]?[0-9]+)?$/i`
fn isNumericLike(s: []const u8) bool {
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    const int_start = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == int_start) return false;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == frac_start) return false;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const exp_start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == exp_start) return false;
    }
    return i == s.len;
}

/// Spec §7.1: only `\\`, `\"`, `\n`, `\r`, `\t` and `\u00xx` for the other control characters.
fn writeQuoted(w: *Writer, s: []const u8) WriterError!void {
    try w.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const escape: []const u8 = switch (c) {
            '\\' => "\\\\",
            '"' => "\\\"",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0...8, 11, 12, 14...0x1f => {
                try w.writeAll(s[start..i]);
                try w.print("\\u{x:0>4}", .{c});
                start = i + 1;
                continue;
            },
            else => continue,
        };
        try w.writeAll(s[start..i]);
        try w.writeAll(escape);
        start = i + 1;
    }
    try w.writeAll(s[start..]);
    try w.writeByte('"');
}

/// Rewrites a JSON number in the canonical form of spec §2: plain decimal for zero and for
/// magnitudes from 1e-6 up to but not including 1e21, no trailing fractional zeros, no `-0`,
/// and exponent form with an explicit sign outside that range (`1e+21`, `1.5e-7`). This is the
/// form ECMAScript's Number-to-string conversion gives.
fn writeNumber(w: *Writer, json: []const u8) WriterError!void {
    var i: usize = 0;
    const negative = json[0] == '-';
    if (negative) i += 1;

    // `digits` holds the significant digits; the value is 0.digits × 10^point.
    var digit_buf: [48]u8 = undefined;
    var len: usize = 0;
    var point: i32 = 0;
    while (i < json.len and std.ascii.isDigit(json[i])) : (i += 1) {
        digit_buf[len] = json[i];
        len += 1;
        point += 1;
    }
    if (i < json.len and json[i] == '.') {
        i += 1;
        while (i < json.len and std.ascii.isDigit(json[i])) : (i += 1) {
            digit_buf[len] = json[i];
            len += 1;
        }
    }
    if (i < json.len and (json[i] == 'e' or json[i] == 'E')) {
        point += std.fmt.parseInt(i32, json[i + 1 ..], 10) catch unreachable;
    }
    var digits: []const u8 = digit_buf[0..len];
    while (digits.len > 0 and digits[0] == '0') {
        digits = digits[1..];
        point -= 1;
    }
    while (digits.len > 0 and digits[digits.len - 1] == '0') digits = digits[0 .. digits.len - 1];

    if (digits.len == 0) return w.writeByte('0');
    if (negative) try w.writeByte('-');

    const k: i32 = @intCast(digits.len);
    if (point >= k and point <= 21) {
        try w.writeAll(digits);
        try w.splatByteAll('0', @intCast(point - k));
    } else if (point > 0 and point <= 21) {
        const whole: usize = @intCast(point);
        try w.writeAll(digits[0..whole]);
        try w.writeByte('.');
        try w.writeAll(digits[whole..]);
    } else if (point > -6 and point <= 0) {
        try w.writeAll("0.");
        try w.splatByteAll('0', @intCast(-point));
        try w.writeAll(digits);
    } else {
        try w.writeByte(digits[0]);
        if (digits.len > 1) {
            try w.writeByte('.');
            try w.writeAll(digits[1..]);
        }
        const exponent = point - 1;
        try w.writeByte('e');
        try w.writeByte(if (exponent < 0) '-' else '+');
        try w.print("{d}", .{@abs(exponent)});
    }
}
