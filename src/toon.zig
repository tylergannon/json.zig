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

/// How null fields are handled in TOON tables (§9.3) and keyed tables (§9.5).
///
/// Only table rows are affected; root objects, standalone nested structs, list items, and the
/// outer container of a keyed table always follow `Json(T).encode`'s omission rules.
pub const TabularNulls = enum {
    /// Strict TOON 4.4 form of `Json(T).encode`: optional fields that are not required are
    /// omitted when null, so rows that omit different fields become a list.
    strict,
    /// In tables and keyed tables only, omitted non-required fields that are null are written
    /// as `null` cells so rows keep the same keys and stay a table. Non-table objects still
    /// omit them.
    fill_cells,
    /// Like `fill_cells`, plus any struct or union column (required or not, including an
    /// optional struct or a nested struct whose leaves are all null) that is `null` in every
    /// row is dropped from the header and rows. If dropping would leave no columns, falls back
    /// to `fill_cells` so every row stays visible.
    drop_null_columns,
};

pub const Options = struct {
    /// Separates table cells and inline array values, and is declared in every header.
    delimiter: Delimiter = .comma,
    /// Spaces per nesting level. Must be at least 1.
    indent: u8 = 2,
    /// How null fields are handled inside tables and keyed tables.
    tabular_nulls: TabularNulls = .strict,
    /// Omit struct and union payload fields whose value is an empty slice or zero-length
    /// array (`[]`, including a non-null optional holding an empty slice). Does not affect
    /// empty strings (`[]const u8`), `Map` entries, root arrays, or elements of arrays.
    omit_empty_slices: bool = false,
};

pub fn encode(comptime T: type, writer: *Writer, value: *const T, options: Options) Error!void {
    std.debug.assert(options.indent >= 1);
    try validate(T, value, 0);
    var emitter: Emitter = .{
        .w = writer,
        .delim = options.delimiter.byte(),
        .indent = options.indent,
        .tabular_nulls = options.tabular_nulls,
        .omit_empty_slices = options.omit_empty_slices,
    };
    try emitter.root(T, value);
}

// --- what a value is in the JSON data model ----------------------------------------------

const Kind = enum { primitive, object, array };

const VisitMode = struct {
    fill: bool = false,
    omit_empty_slices: bool = false,
};

const TablePlan = enum { strict, fill, drop };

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

/// True when `v` is a non-text slice or array with length 0, including a non-null optional
/// holding an empty slice/array. Returns false for `null`, strings (`[]const u8`/`[]u8`),
/// and non-array types.
fn isEmptyArrayField(comptime F: type, v: *const F) bool {
    if (comptime meta.isText(F)) return false;
    return switch (@typeInfo(F)) {
        .pointer => v.*.len == 0,
        .array => |a| a.len == 0,
        .optional => |o| if (v.*) |*p| isEmptyArrayField(o.child, p) else false,
        else => false,
    };
}

/// Visits the entries of an object value in the order `Json(T).encode` writes them, calling
/// `ctx.entry(key, ChildType, child_pointer)`. On structs and union payloads, empty slices are
/// skipped first when `mode.omit_empty_slices` is set (never filled as `null`), and a null
/// field that is not required is skipped unless `mode.fill` is set. `Map` entries are always
/// visited as-is. Stops early, returning false, when `entry` returns false.
fn forEach(comptime T: type, v: *const T, mode: VisitMode, ctx: anytype) WriterError!bool {
    comptime @setEvalBranchQuota(2_000_000);
    switch (@typeInfo(T)) {
        .optional => |o| return forEach(o.child, &v.*.?, mode, ctx),
        .@"struct" => |s| {
            if (comptime meta.isMap(T)) {
                for (v.entries) |*e| {
                    if (!try ctx.entry(e.key, T.Value, &e.value)) return false;
                }
                return true;
            }
            const sm = comptime meta.structMeta(T);
            inline for (s.field_names, s.field_types, 0..) |name, F, i| {
                const field_ptr = &@field(v.*, name);
                if (mode.omit_empty_slices and isEmptyArrayField(F, field_ptr)) {
                    // Omitted empty array field (never filled as null).
                } else if (comptime sm.fields[i].required) {
                    if (!try ctx.entry(name, F, field_ptr)) return false;
                } else if (mode.fill) {
                    if (!try ctx.entry(name, F, field_ptr)) return false;
                } else if (field_ptr.*) |*p| {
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
                    return forEach(@TypeOf(payload.*), payload, mode, ctx);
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

fn count(comptime T: type, v: *const T, mode: VisitMode) usize {
    var counter: Counter = .{};
    _ = forEach(T, v, mode, &counter) catch unreachable;
    return counter.n;
}

// --- shape: which values can share a table -----------------------------------------------

/// True when any two values of `T` can be rows of one table under strict/fill modes: a struct
/// with at least one field, no omittable field, and only primitive or likewise-fixed struct
/// columns. (Under `drop_null_columns`, optional primitive columns may still be dropped.)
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
fn conforms(comptime A: type, a: *const A, comptime B: type, b: *const B, mode: VisitMode) WriterError!bool {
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
            const n = count(A, a, mode);
            if (n == 0 or n != count(B, b, mode)) return false;
            var ctx: ConformCtx(B) = .{ .b = b, .mode = mode };
            return forEach(A, a, mode, &ctx);
        },
    }
}

fn ConformCtx(comptime B: type) type {
    return struct {
        b: *const B,
        mode: VisitMode,

        fn entry(self: *@This(), key: []const u8, comptime C: type, child: *const C) WriterError!bool {
            var match: MatchCtx(C) = .{ .key = key, .child = child, .mode = self.mode };
            _ = try forEach(B, self.b, self.mode, &match);
            return match.ok;
        }
    };
}

fn MatchCtx(comptime C: type) type {
    return struct {
        key: []const u8,
        child: *const C,
        mode: VisitMode,
        ok: bool = false,

        fn entry(self: *@This(), key: []const u8, comptime D: type, other: *const D) WriterError!bool {
            if (!std.mem.eql(u8, self.key, key)) return true;
            self.ok = try conforms(C, self.child, D, other, self.mode);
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

/// Spec §9.3 tabular detection for a non-empty array under `mode`.
fn isTable(comptime E: type, items: []const E, mode: VisitMode) WriterError!bool {
    if (comptime staticKind(E)) |k| {
        if (comptime k != .object) return false;
    }
    if (comptime staticRow(E)) return true;
    for (items) |*item| {
        if (!try conforms(E, &items[0], E, item, mode)) return false;
    }
    return true;
}

/// False when no value of `T` can take the keyed tabular form of spec §9.5, which needs every
/// written outer entry value to be an object.
fn maybeKeyed(comptime T: type, omit_empty_slices: bool) bool {
    const can_strict = comptime maybeKeyedStatic(T, false);
    if (can_strict) return true;
    if (!omit_empty_slices) return false;
    return comptime maybeKeyedStatic(T, true);
}

fn maybeKeyedStatic(comptime T: type, comptime omit_empty_slices: bool) bool {
    comptime {
        @setEvalBranchQuota(2_000_000);
        switch (@typeInfo(T)) {
            .optional => |o| return maybeKeyedStatic(o.child, omit_empty_slices),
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
                    if (sm.fields[i].required and k != .object) {
                        if (!(omit_empty_slices and k == .array)) return false;
                    }
                }
                return true;
            },
            else => return false,
        }
    }
}

/// Spec §9.5 keyed tabular detection: at least two outer entries (using strict outer omission),
/// every one an object conforming to the first under `row_mode`.
fn isKeyedWithMode(comptime T: type, v: *const T, outer_mode: VisitMode, row_mode: VisitMode) WriterError!bool {
    if (!maybeKeyed(T, outer_mode.omit_empty_slices)) return false;
    if (count(T, v, outer_mode) < 2) return false;
    var ctx: KeyedCtx(T) = .{ .v = v, .outer_mode = outer_mode, .row_mode = row_mode };
    return forEach(T, v, outer_mode, &ctx);
}

fn KeyedCtx(comptime T: type) type {
    return struct {
        v: *const T,
        outer_mode: VisitMode,
        row_mode: VisitMode,

        fn entry(self: *@This(), _: []const u8, comptime C: type, child: *const C) WriterError!bool {
            // Two primitives conform to each other, but a keyed table needs rows: scalars, or
            // optional structs that are all null, are ordinary `key: value` lines.
            if (kindOf(C, child) != .object) return false;
            var first: FirstConformsCtx(C) = .{ .child = child, .row_mode = self.row_mode };
            _ = try forEach(T, self.v, self.outer_mode, &first);
            return first.ok;
        }
    };
}

fn FirstConformsCtx(comptime C: type) type {
    return struct {
        child: *const C,
        row_mode: VisitMode,
        ok: bool = false,

        fn entry(self: *@This(), _: []const u8, comptime D: type, first: *const D) WriterError!bool {
            self.ok = try conforms(D, first, C, self.child, self.row_mode);
            return false;
        }
    };
}

// --- drop_null_columns: plain-struct bitset fast path & general path-based fallback -------

/// True when `T` (unwrapping optionals) is a plain struct whose nested plain-struct tree
/// contains no direct `union` or `Map` fields. Such row types use the O(rows * cols) stack
/// bitset for `drop_null_columns`.
fn isBitsetRow(comptime T: type) bool {
    comptime {
        @setEvalBranchQuota(2_000_000);
        const B = Bare(T);
        if (!isPlainStruct(B)) return false;
        return !hasDirectUnionOrMap(B);
    }
}

fn hasDirectUnionOrMap(comptime T: type) bool {
    comptime {
        @setEvalBranchQuota(2_000_000);
        const B = Bare(T);
        if (meta.isMap(B) or @typeInfo(B) == .@"union") return true;
        if (!isPlainStruct(B)) return false;
        for (@typeInfo(B).@"struct".field_types) |F| {
            if (hasDirectUnionOrMap(F)) return true;
        }
        return false;
    }
}

/// Number of field slots in plain struct `T` and any plain structs nested inside it.
fn slotCount(comptime T: type) usize {
    comptime {
        @setEvalBranchQuota(2_000_000);
        const B = Bare(T);
        if (!isPlainStruct(B)) return 0;
        var n: usize = 0;
        for (@typeInfo(B).@"struct".field_types) |F| {
            n += 1 + slotCount(F);
        }
        return n;
    }
}

fn isArrayType(comptime T: type) bool {
    if (meta.isText(T)) return false;
    return switch (@typeInfo(T)) {
        .pointer, .array => true,
        else => false,
    };
}

fn BitsetPlan(comptime S: type) type {
    const N = comptime slotCount(S);
    return struct {
        const Self = @This();

        const Flags = struct {
            non_null: [N]bool = @splat(false),
            has_null: [N]bool = @splat(false),
            has_present: [N]bool = @splat(false),
        };

        const MaskResult = struct {
            any_present: bool,
            any_kept: bool,
        };

        drop: [N]bool = @splat(false),
        ok: bool = false,

        fn fromSlice(comptime E: type, items: []const E, omit_empty_slices: bool) Self {
            for (items) |*item| {
                if (kindOf(E, item) != .object) return .{};
            }
            var flags: Flags = .{};
            for (items) |*item| {
                scanStruct(S, bare(E, item), omit_empty_slices, &flags, 0);
            }
            return finalize(&flags);
        }

        fn fromMap(comptime M: type, m: *const M, omit_empty_slices: bool) Self {
            if (m.entries.len < 2) return .{};
            for (m.entries) |*e| {
                if (kindOf(M.Value, &e.value) != .object) return .{};
            }
            var flags: Flags = .{};
            for (m.entries) |*e| {
                scanStruct(S, bare(M.Value, &e.value), omit_empty_slices, &flags, 0);
            }
            return finalize(&flags);
        }

        fn finalize(flags: *const Flags) Self {
            var self: Self = .{};
            const res = computeMask(S, flags, &self.drop, 0);
            self.ok = res.any_kept and checkConform(S, flags, &self.drop, 0);
            return self;
        }

        fn scanStruct(comptime T: type, v: *const T, omit_empty_slices: bool, flags: *Flags, comptime base: usize) void {
            const s = @typeInfo(T).@"struct";
            comptime var idx: usize = base;
            inline for (s.field_names, s.field_types) |name, F| {
                const my = idx;
                idx += 1;
                const child_base = idx;
                idx += comptime slotCount(F);

                const field_ptr = &@field(v.*, name);
                if (omit_empty_slices and isEmptyArrayField(F, field_ptr)) {
                    // Omitted empty array field: not present in this row.
                } else {
                    flags.has_present[my] = true;
                    if (comptime @typeInfo(F) == .optional) {
                        if (field_ptr.*) |*p| {
                            flags.non_null[my] = true;
                            if (comptime isPlainStruct(@typeInfo(F).optional.child)) {
                                scanStruct(@typeInfo(F).optional.child, p, omit_empty_slices, flags, child_base);
                            }
                        } else {
                            flags.has_null[my] = true;
                        }
                    } else {
                        flags.non_null[my] = true;
                        if (comptime isPlainStruct(F)) {
                            scanStruct(F, field_ptr, omit_empty_slices, flags, child_base);
                        }
                    }
                }
            }
        }

        fn computeMask(comptime T: type, flags: *const Flags, drop: *[N]bool, comptime base: usize) MaskResult {
            const s = @typeInfo(T).@"struct";
            comptime var idx: usize = base;
            var any_present = false;
            var any_kept = false;
            inline for (s.field_types) |F| {
                const my = idx;
                idx += 1;
                const child_base = idx;
                idx += comptime slotCount(F);

                if (!flags.has_present[my]) {
                    drop[my] = true;
                } else {
                    any_present = true;
                    if (!flags.non_null[my]) {
                        drop[my] = true;
                    } else if (comptime isPlainStruct(Bare(F))) {
                        if (flags.has_null[my]) {
                            drop[my] = false;
                            any_kept = true;
                        } else {
                            const child = computeMask(Bare(F), flags, drop, child_base);
                            if (child.any_present and !child.any_kept) {
                                drop[my] = true;
                            } else {
                                drop[my] = false;
                                any_kept = true;
                            }
                        }
                    } else {
                        drop[my] = false;
                        any_kept = true;
                    }
                }
            }
            return .{ .any_present = any_present, .any_kept = any_kept };
        }

        fn checkConform(comptime T: type, flags: *const Flags, drop: *const [N]bool, comptime base: usize) bool {
            const s = @typeInfo(T).@"struct";
            comptime var idx: usize = base;
            var kept_count: usize = 0;
            inline for (s.field_types) |F| {
                const my = idx;
                idx += 1;
                const child_base = idx;
                idx += comptime slotCount(F);

                if (!drop[my]) {
                    kept_count += 1;
                    if (comptime isArrayType(Bare(F))) {
                        // A kept array column has at least one non-empty array; arrays never conform.
                        return false;
                    } else if (comptime isPlainStruct(Bare(F))) {
                        if (flags.has_null[my]) return false; // mixed null and object
                        if (!checkConform(Bare(F), flags, drop, child_base)) return false;
                    }
                }
            }
            return kept_count > 0;
        }
    };
}

// --- General row source & path-based drop_null_columns (unions, Maps, heterogeneous keyed) --

const PathBuf = struct {
    keys: [diag.max_depth][]const u8 = undefined,
    len: usize = 0,

    fn slice(self: *const PathBuf) []const []const u8 {
        return self.keys[0..self.len];
    }

    fn push(self: *PathBuf, key: []const u8) void {
        self.keys[self.len] = key;
        self.len += 1;
    }

    fn pop(self: *PathBuf) void {
        self.len -= 1;
    }
};

fn ArraySource(comptime E: type) type {
    return struct {
        items: []const E,

        fn forEachRow(self: @This(), ctx: anytype) WriterError!bool {
            for (self.items) |*item| {
                if (!try ctx.row(E, item)) return false;
            }
            return true;
        }
    };
}

fn KeyedSource(comptime T: type) type {
    return struct {
        v: *const T,
        outer_mode: VisitMode,

        fn forEachRow(self: @This(), ctx: anytype) WriterError!bool {
            const Ctx = @TypeOf(ctx);
            const Adapter = struct {
                inner: Ctx,

                fn entry(a: *@This(), _: []const u8, comptime C: type, child: *const C) WriterError!bool {
                    return a.inner.row(C, child);
                }
            };
            var adapter: Adapter = .{ .inner = ctx };
            return forEach(T, self.v, self.outer_mode, &adapter);
        }
    };
}

const LookupKind = enum { absent, null_val, other, plain_struct };

fn lookupAt(comptime T: type, v: *const T, path: []const []const u8, omit_empty_slices: bool) LookupKind {
    if (path.len == 0) {
        if (comptime @typeInfo(T) == .optional) {
            if (v.*) |*p| return lookupAt(@typeInfo(T).optional.child, p, path, omit_empty_slices);
            return .null_val;
        }
        if (comptime isPlainStruct(T)) return .plain_struct;
        // Primitives, arrays, Maps, and unions (which always carry a non-null discriminator).
        return .other;
    }
    if (kindOf(T, v) != .object) return .absent;
    var ctx: LookupCtx = .{ .target = path[0], .rest = path[1..], .omit_empty_slices = omit_empty_slices };
    _ = forEach(T, v, .{ .fill = true, .omit_empty_slices = omit_empty_slices }, &ctx) catch unreachable;
    return ctx.result;
}

const LookupCtx = struct {
    target: []const u8,
    rest: []const []const u8,
    omit_empty_slices: bool,
    result: LookupKind = .absent,

    fn entry(self: *LookupCtx, name: []const u8, comptime C: type, child: *const C) WriterError!bool {
        if (!std.mem.eql(u8, self.target, name)) return true;
        self.result = lookupAt(C, child, self.rest, self.omit_empty_slices);
        return false;
    }
};

/// Returns true iff the struct/union column at `path` should be dropped across all rows of `source`.
/// Must only be called for struct or union fields (never direct keys of a `Map`).
fn isPathDropped(source: anytype, path: *PathBuf, omit_empty_slices: bool) bool {
    const Scan = struct {
        path: []const []const u8,
        omit_empty_slices: bool,
        saw_other: bool = false,
        saw_plain_struct: bool = false,
        saw_null_or_absent: bool = false,

        fn row(self: *@This(), comptime R: type, r: *const R) WriterError!bool {
            switch (lookupAt(R, r, self.path, self.omit_empty_slices)) {
                .absent, .null_val => self.saw_null_or_absent = true,
                .plain_struct => self.saw_plain_struct = true,
                .other => {
                    self.saw_other = true;
                    return false;
                },
            }
            return true;
        }
    };
    var scan: Scan = .{ .path = path.slice(), .omit_empty_slices = omit_empty_slices };
    _ = source.forEachRow(&scan) catch unreachable;

    if (scan.saw_other) return false;
    if (!scan.saw_plain_struct) return true; // absent or null in every row
    if (scan.saw_null_or_absent) return false; // mixed null/absent and struct

    // Every row has a non-null plain struct at `path`. Drop the group iff at least one row
    // has a field here and every field across all rows is itself dropped.
    const Source = @TypeOf(source);
    const GroupScan = struct {
        const Self = @This();
        source: Source,
        path: *PathBuf,
        omit_empty_slices: bool,
        had_field: bool = false,
        any_live: bool = false,

        fn row(self: *Self, comptime R: type, r: *const R) WriterError!bool {
            return self.walk(R, r, 0);
        }

        fn walk(self: *Self, comptime T: type, v: *const T, step: usize) WriterError!bool {
            if (step == self.path.len) {
                const FieldCheck = struct {
                    parent: *Self,

                    fn entry(fc: *@This(), name: []const u8, comptime _: type, _: anytype) WriterError!bool {
                        fc.parent.had_field = true;
                        fc.parent.path.push(name);
                        const dropped = isPathDropped(fc.parent.source, fc.parent.path, fc.parent.omit_empty_slices);
                        fc.parent.path.pop();
                        if (!dropped) {
                            fc.parent.any_live = true;
                            return false;
                        }
                        return true;
                    }
                };
                var fc: FieldCheck = .{ .parent = self };
                return forEach(T, v, .{ .fill = true, .omit_empty_slices = self.omit_empty_slices }, &fc);
            }
            const StepCtx = struct {
                parent: *Self,
                step: usize,
                cont: bool = true,

                fn entry(sc: *@This(), name: []const u8, comptime C: type, child: *const C) WriterError!bool {
                    if (!std.mem.eql(u8, sc.parent.path.keys[sc.step], name)) return true;
                    sc.cont = try sc.parent.walk(C, child, sc.step + 1);
                    return false;
                }
            };
            var sc: StepCtx = .{ .parent = self, .step = step };
            _ = try forEach(T, v, .{ .fill = true, .omit_empty_slices = self.omit_empty_slices }, &sc);
            return sc.cont;
        }
    };
    var gscan: GroupScan = .{ .source = source, .path = path, .omit_empty_slices = omit_empty_slices };
    _ = source.forEachRow(&gscan) catch unreachable;
    return gscan.had_field and !gscan.any_live;
}

/// Visits the non-dropped entries of an object `v` at `path` under `drop_null_columns`.
/// Direct keys of a `Map` are never dropped; struct and union fields are filtered via `isPathDropped`.
fn forEachLive(source: anytype, comptime T: type, v: *const T, path: *PathBuf, omit_empty_slices: bool, ctx: anytype) WriterError!bool {
    const Source = @TypeOf(source);
    const Ctx = @TypeOf(ctx);
    const is_map = comptime meta.isMap(Bare(T));
    const FilterCtx = struct {
        source: Source,
        path: *PathBuf,
        omit_empty_slices: bool,
        inner: Ctx,

        fn entry(self: *@This(), name: []const u8, comptime C: type, child: *const C) WriterError!bool {
            self.path.push(name);
            defer self.path.pop();
            if (comptime !is_map) {
                if (isPathDropped(self.source, self.path, self.omit_empty_slices)) return true;
            }
            return self.inner.entry(name, C, child);
        }
    };
    var fctx: FilterCtx = .{
        .source = source,
        .path = path,
        .omit_empty_slices = omit_empty_slices,
        .inner = ctx,
    };
    return forEach(T, v, .{ .fill = true, .omit_empty_slices = omit_empty_slices }, &fctx);
}

fn liveCount(source: anytype, comptime T: type, v: *const T, path: *PathBuf, omit_empty_slices: bool) usize {
    var counter: Counter = .{};
    _ = forEachLive(source, T, v, path, omit_empty_slices, &counter) catch unreachable;
    return counter.n;
}

fn conformsDropped(source: anytype, comptime A: type, a: *const A, comptime B: type, b: *const B, path: *PathBuf, omit_empty_slices: bool) WriterError!bool {
    const ka = kindOf(A, a);
    if (ka != kindOf(B, b)) return false;
    switch (ka) {
        .primitive => return true,
        .array => return false,
        .object => {
            const n = liveCount(source, A, a, path, omit_empty_slices);
            if (n == 0 or n != liveCount(source, B, b, path, omit_empty_slices)) return false;
            const Source = @TypeOf(source);
            const Ctx = struct {
                source: Source,
                b: *const B,
                path: *PathBuf,
                omit_empty_slices: bool,

                fn entry(self: *@This(), key: []const u8, comptime C: type, child: *const C) WriterError!bool {
                    const Match = struct {
                        source: Source,
                        key: []const u8,
                        child: *const C,
                        path: *PathBuf,
                        omit_empty_slices: bool,
                        ok: bool = false,

                        fn entry(m: *@This(), bkey: []const u8, comptime D: type, other: *const D) WriterError!bool {
                            if (!std.mem.eql(u8, m.key, bkey)) return true;
                            m.ok = try conformsDropped(m.source, C, m.child, D, other, m.path, m.omit_empty_slices);
                            return false;
                        }
                    };
                    // `self.path` currently includes `key` (pushed by forEachLive on `a`);
                    // pop it temporarily so forEachLive on `b` pushes its own keys at the same level.
                    self.path.pop();
                    defer self.path.push(key);
                    var match: Match = .{
                        .source = self.source,
                        .key = key,
                        .child = child,
                        .path = self.path,
                        .omit_empty_slices = self.omit_empty_slices,
                    };
                    _ = try forEachLive(self.source, B, self.b, self.path, self.omit_empty_slices, &match);
                    return match.ok;
                }
            };
            var ctx: Ctx = .{ .source = source, .b = b, .path = path, .omit_empty_slices = omit_empty_slices };
            return forEachLive(source, A, a, path, omit_empty_slices, &ctx);
        },
    }
}

fn isTableDropGeneral(comptime E: type, items: []const E, omit_empty_slices: bool) WriterError!bool {
    if (comptime staticKind(E)) |k| {
        if (comptime k != .object) return false;
    }
    const source: ArraySource(E) = .{ .items = items };
    var path: PathBuf = .{};
    for (items) |*item| {
        if (!try conformsDropped(source, E, &items[0], E, item, &path, omit_empty_slices)) return false;
    }
    return true;
}

fn isKeyedDropGeneral(comptime T: type, v: *const T, outer_mode: VisitMode) WriterError!bool {
    if (!maybeKeyed(T, outer_mode.omit_empty_slices)) return false;
    if (count(T, v, outer_mode) < 2) return false;
    const source: KeyedSource(T) = .{ .v = v, .outer_mode = outer_mode };
    const CheckCtx = struct {
        source: KeyedSource(T),

        fn entry(self: *@This(), _: []const u8, comptime C: type, child: *const C) WriterError!bool {
            if (kindOf(C, child) != .object) return false;
            const FirstCtx = struct {
                source: KeyedSource(T),
                child: *const C,
                ok: bool = false,

                fn entry(f: *@This(), _: []const u8, comptime D: type, first: *const D) WriterError!bool {
                    var path: PathBuf = .{};
                    f.ok = try conformsDropped(f.source, D, first, C, f.child, &path, f.source.outer_mode.omit_empty_slices);
                    return false;
                }
            };
            var first: FirstCtx = .{ .source = self.source, .child = child };
            _ = try forEach(T, self.source.v, self.source.outer_mode, &first);
            return first.ok;
        }
    };
    var ctx: CheckCtx = .{ .source = source };
    return forEach(T, v, outer_mode, &ctx);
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
    tabular_nulls: TabularNulls,
    omit_empty_slices: bool,
    /// Nothing written yet: the first line gets no newline before it, and the last none after.
    fresh: bool = true,

    fn outerMode(self: *const Emitter) VisitMode {
        return .{ .fill = false, .omit_empty_slices = self.omit_empty_slices };
    }

    fn rowMode(self: *const Emitter, plan: TablePlan) VisitMode {
        return .{ .fill = plan != .strict, .omit_empty_slices = self.omit_empty_slices };
    }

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
                if (try self.tryKeyedTable(null, T, v, 0, true)) return;
                var ctx: FieldsCtx = .{ .e = self, .depth = 0 };
                _ = try forEach(T, v, self.outerMode(), &ctx);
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
                if (try self.tryKeyedTable(name, C, child, depth, false)) return;
                try self.key(name);
                try self.w.writeByte(':');
                var ctx: FieldsCtx = .{ .e = self, .depth = depth + 1 };
                _ = try forEach(C, child, self.outerMode(), &ctx);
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
            return;
        }

        if (position != .item) {
            if (self.tabular_nulls == .drop_null_columns) {
                if (comptime isBitsetRow(E)) {
                    const S = Bare(E);
                    const bp = BitsetPlan(S).fromSlice(E, items, self.omit_empty_slices);
                    if (bp.ok) {
                        try self.bracket(items.len, false);
                        try self.fieldListBitset(S, &bp.drop);
                        try self.w.writeByte(':');
                        for (items) |*item| {
                            try self.line(depth + 1);
                            var first_cell = true;
                            try self.cellsBitset(S, bare(E, item), &bp.drop, 0, &first_cell);
                        }
                        return;
                    }
                } else if (try isTableDropGeneral(E, items, self.omit_empty_slices)) {
                    const source: ArraySource(E) = .{ .items = items };
                    var path: PathBuf = .{};
                    try self.bracket(items.len, false);
                    try self.fieldListDropped(source, E, &items[0], &path);
                    try self.w.writeByte(':');
                    for (items) |*item| {
                        try self.line(depth + 1);
                        var first_cell = true;
                        try self.cellsDropped(source, E, &items[0], E, item, &path, &first_cell);
                    }
                    return;
                }
            }

            const plan: ?TablePlan = switch (self.tabular_nulls) {
                .strict => if (try isTable(E, items, self.rowMode(.strict))) .strict else null,
                .fill_cells, .drop_null_columns => if (try isTable(E, items, self.rowMode(.fill)))
                    .fill
                else if (try isTable(E, items, self.rowMode(.strict)))
                    .strict
                else
                    null,
            };
            if (plan) |p| {
                const rm = self.rowMode(p);
                try self.bracket(items.len, false);
                try self.fieldList(E, &items[0], rm);
                try self.w.writeByte(':');
                for (items) |*item| {
                    try self.line(depth + 1);
                    var first_cell = true;
                    try self.cells(E, &items[0], E, item, rm, &first_cell);
                }
                return;
            }
        }

        try self.bracket(items.len, false);
        try self.w.writeByte(':');
        for (items) |*item| {
            try self.line(depth + 1);
            try self.w.writeByte('-');
            try self.listItem(E, item, depth + 1);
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
                _ = try forEach(E, item, self.outerMode(), &ctx);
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
    fn fieldList(self: *Emitter, comptime F: type, first: *const F, mode: VisitMode) WriterError!void {
        try self.w.writeByte('{');
        var ctx: FieldListCtx = .{ .e = self, .mode = mode };
        _ = try forEach(F, first, mode, &ctx);
        try self.w.writeByte('}');
    }

    const FieldListCtx = struct {
        e: *Emitter,
        mode: VisitMode,
        first: bool = true,

        fn entry(self: *FieldListCtx, name: []const u8, comptime C: type, child: *const C) WriterError!bool {
            if (!self.first) try self.e.w.writeByte(self.e.delim);
            self.first = false;
            try self.e.key(name);
            if (kindOf(C, child) == .object) try self.e.fieldList(C, child, self.mode);
            return true;
        }
    };

    /// `{a,b{c,d}}` from a `BitsetPlan` drop mask (O(cols), no row lookup).
    fn fieldListBitset(self: *Emitter, comptime S: type, drop: *const [slotCount(S)]bool) WriterError!void {
        try self.fieldListBitsetAt(S, S, drop, 0);
    }

    fn fieldListBitsetAt(self: *Emitter, comptime Root: type, comptime T: type, drop: *const [slotCount(Root)]bool, comptime base: usize) WriterError!void {
        try self.w.writeByte('{');
        const s = @typeInfo(T).@"struct";
        comptime var idx: usize = base;
        var first = true;
        inline for (s.field_names, s.field_types) |name, F| {
            const my = idx;
            idx += 1;
            const child_base = idx;
            idx += comptime slotCount(F);
            if (!drop[my]) {
                if (!first) try self.w.writeByte(self.delim);
                first = false;
                try self.key(name);
                if (comptime isPlainStruct(Bare(F))) {
                    try self.fieldListBitsetAt(Root, Bare(F), drop, child_base);
                }
            }
        }
        try self.w.writeByte('}');
    }

    fn cellsBitset(self: *Emitter, comptime Root: type, row: *const Root, drop: *const [slotCount(Root)]bool, comptime base: usize, first_cell: *bool) WriterError!void {
        try self.cellsBitsetAt(Root, Root, row, drop, base, first_cell);
    }

    fn cellsBitsetAt(self: *Emitter, comptime Root: type, comptime T: type, row: *const T, drop: *const [slotCount(Root)]bool, comptime base: usize, first_cell: *bool) WriterError!void {
        const s = @typeInfo(T).@"struct";
        comptime var idx: usize = base;
        inline for (s.field_names, s.field_types) |name, F| {
            const my = idx;
            idx += 1;
            const child_base = idx;
            idx += comptime slotCount(F);
            if (!drop[my]) {
                const ptr = &@field(row.*, name);
                if (comptime isPlainStruct(Bare(F))) {
                    try self.cellsBitsetAt(Root, Bare(F), bare(F, ptr), drop, child_base, first_cell);
                } else {
                    if (!first_cell.*) try self.w.writeByte(self.delim);
                    first_cell.* = false;
                    try self.primitive(F, ptr, false);
                }
            }
        }
    }

    /// `{a,b{c,d}}` for the general `drop_null_columns` path (unions, Maps, heterogeneous keyed).
    fn fieldListDropped(self: *Emitter, source: anytype, comptime F: type, first: *const F, path: *PathBuf) WriterError!void {
        try self.w.writeByte('{');
        const Source = @TypeOf(source);
        const Ctx = struct {
            e: *Emitter,
            source: Source,
            path: *PathBuf,
            first: bool = true,

            fn entry(self_ctx: *@This(), name: []const u8, comptime C: type, child: *const C) WriterError!bool {
                if (!self_ctx.first) try self_ctx.e.w.writeByte(self_ctx.e.delim);
                self_ctx.first = false;
                try self_ctx.e.key(name);
                if (kindOf(C, child) == .object) {
                    try self_ctx.e.fieldListDropped(self_ctx.source, C, child, self_ctx.path);
                }
                return true;
            }
        };
        var ctx: Ctx = .{ .e = self, .source = source, .path = path };
        _ = try forEachLive(source, F, first, path, self.omit_empty_slices, &ctx);
        try self.w.writeByte('}');
    }

    fn cellsDropped(self: *Emitter, source: anytype, comptime F: type, first: *const F, comptime R: type, row: *const R, path: *PathBuf, first_cell: *bool) WriterError!void {
        const Source = @TypeOf(source);
        const Ctx = struct {
            e: *Emitter,
            source: Source,
            row: *const R,
            path: *PathBuf,
            first_cell: *bool,

            fn entry(self_ctx: *@This(), name: []const u8, comptime C: type, first_val: *const C) WriterError!bool {
                const Found = struct {
                    e: *Emitter,
                    source: Source,
                    name: []const u8,
                    first_val: *const C,
                    path: *PathBuf,
                    first_cell: *bool,

                    fn entry(fc: *@This(), rname: []const u8, comptime D: type, val: *const D) WriterError!bool {
                        if (!std.mem.eql(u8, fc.name, rname)) return true;
                        if (kindOf(D, val) == .object) {
                            try fc.e.cellsDropped(fc.source, C, fc.first_val, D, val, fc.path, fc.first_cell);
                        } else {
                            if (!fc.first_cell.*) try fc.e.w.writeByte(fc.e.delim);
                            fc.first_cell.* = false;
                            try fc.e.primitive(D, val, false);
                        }
                        return false;
                    }
                };
                self_ctx.path.pop();
                defer self_ctx.path.push(name);
                var found: Found = .{
                    .e = self_ctx.e,
                    .source = self_ctx.source,
                    .name = name,
                    .first_val = first_val,
                    .path = self_ctx.path,
                    .first_cell = self_ctx.first_cell,
                };
                _ = try forEachLive(self_ctx.source, R, self_ctx.row, self_ctx.path, self_ctx.e.omit_empty_slices, &found);
                return true;
            }
        };
        var ctx: Ctx = .{ .e = self, .source = source, .row = row, .path = path, .first_cell = first_cell };
        _ = try forEachLive(source, F, first, path, self.omit_empty_slices, &ctx);
    }

    /// The cells of one row: the leaf values of `row`, in the key order of `first`.
    fn cells(self: *Emitter, comptime F: type, first: *const F, comptime R: type, row: *const R, mode: VisitMode, first_cell: *bool) WriterError!void {
        if (comptime F == R and @typeInfo(F) == .optional) {
            const C = @typeInfo(F).optional.child;
            return self.cells(C, &first.*.?, C, &row.*.?, mode, first_cell);
        }
        if (comptime F == R and isPlainStruct(F)) {
            // Same struct type, so the same keys in the same order: no lookup by name.
            const s = @typeInfo(F).@"struct";
            const sm = comptime meta.structMeta(F);
            inline for (s.field_names, s.field_types, 0..) |name, FieldType, i| {
                const first_ptr = &@field(first.*, name);
                const row_ptr = &@field(row.*, name);
                if (mode.omit_empty_slices and isEmptyArrayField(FieldType, row_ptr)) {
                    // Omitted empty array field.
                } else if (comptime sm.fields[i].required) {
                    try self.cell(FieldType, first_ptr, FieldType, row_ptr, mode, first_cell);
                } else if (mode.fill) {
                    try self.cell(FieldType, first_ptr, FieldType, row_ptr, mode, first_cell);
                } else if (row_ptr.*) |*p| {
                    const C = @typeInfo(FieldType).optional.child;
                    try self.cell(C, &first_ptr.*.?, C, p, mode, first_cell);
                }
            }
            return;
        }
        var ctx: CellsCtx(R) = .{ .e = self, .row = row, .mode = mode, .first_cell = first_cell };
        _ = try forEach(F, first, mode, &ctx);
    }

    fn cell(self: *Emitter, comptime C: type, first: *const C, comptime D: type, value: *const D, mode: VisitMode, first_cell: *bool) WriterError!void {
        if (kindOf(D, value) == .object) return self.cells(C, first, D, value, mode, first_cell);
        if (!first_cell.*) try self.w.writeByte(self.delim);
        first_cell.* = false;
        try self.primitive(D, value, false);
    }

    fn CellsCtx(comptime R: type) type {
        return struct {
            e: *Emitter,
            row: *const R,
            mode: VisitMode,
            first_cell: *bool,

            fn entry(self: *@This(), name: []const u8, comptime C: type, first: *const C) WriterError!bool {
                var found: FoundCtx(C) = .{ .e = self.e, .name = name, .first = first, .mode = self.mode, .first_cell = self.first_cell };
                _ = try forEach(R, self.row, self.mode, &found);
                return true;
            }
        };
    }

    fn FoundCtx(comptime C: type) type {
        return struct {
            e: *Emitter,
            name: []const u8,
            first: *const C,
            mode: VisitMode,
            first_cell: *bool,

            fn entry(self: *@This(), name: []const u8, comptime D: type, value: *const D) WriterError!bool {
                if (!std.mem.eql(u8, self.name, name)) return true;
                try self.e.cell(C, self.first, D, value, self.mode, self.first_cell);
                return false;
            }
        };
    }

    /// Attempts to write `v` as a spec §9.5 keyed table (`key[N:]{fields}:`).
    /// Returns true if written as a keyed table, false if caller should write ordinary fields.
    fn tryKeyedTable(self: *Emitter, name: ?[]const u8, comptime T: type, v: *const T, depth: usize, is_root: bool) WriterError!bool {
        const om = self.outerMode();
        if (!maybeKeyed(T, om.omit_empty_slices)) return false;

        if (self.tabular_nulls == .drop_null_columns) {
            if (comptime meta.isMap(Bare(T)) and isBitsetRow(Bare(T).Value)) {
                const M = Bare(T);
                const S = Bare(M.Value);
                const m = bare(T, v);
                const bp = BitsetPlan(S).fromMap(M, m, self.omit_empty_slices);
                if (bp.ok) {
                    if (is_root) self.fresh = false;
                    if (name) |n| try self.key(n);
                    try self.bracket(m.entries.len, true);
                    try self.fieldListBitset(S, &bp.drop);
                    try self.w.writeByte(':');
                    for (m.entries) |*e| {
                        try self.line(depth + 1);
                        try self.key(e.key);
                        try self.w.writeAll(": ");
                        var first_cell = true;
                        try self.cellsBitset(S, bare(M.Value, &e.value), &bp.drop, 0, &first_cell);
                    }
                    return true;
                }
            } else if (try isKeyedDropGeneral(T, v, om)) {
                if (is_root) self.fresh = false;
                try self.keyedTableDropped(name, T, v, depth, om);
                return true;
            }
        }

        const plan: ?TablePlan = switch (self.tabular_nulls) {
            .strict => if (try isKeyedWithMode(T, v, om, self.rowMode(.strict))) .strict else null,
            .fill_cells, .drop_null_columns => if (try isKeyedWithMode(T, v, om, self.rowMode(.fill)))
                .fill
            else if (try isKeyedWithMode(T, v, om, self.rowMode(.strict)))
                .strict
            else
                null,
        };
        if (plan) |p| {
            if (is_root) self.fresh = false;
            try self.keyedTable(name, T, v, depth, om, self.rowMode(p));
            return true;
        }
        return false;
    }

    /// Spec §9.5: `key[N:]{fields}:` then one `entrykey: cells` row per entry.
    fn keyedTable(self: *Emitter, name: ?[]const u8, comptime T: type, v: *const T, depth: usize, outer_mode: VisitMode, row_mode: VisitMode) WriterError!void {
        if (name) |n| try self.key(n);
        try self.bracket(count(T, v, outer_mode), true);
        var header: KeyedHeaderCtx = .{ .e = self, .row_mode = row_mode };
        _ = try forEach(T, v, outer_mode, &header);
        try self.w.writeByte(':');
        var rows: KeyedRowsCtx(T) = .{ .e = self, .v = v, .depth = depth + 1, .outer_mode = outer_mode, .row_mode = row_mode };
        _ = try forEach(T, v, outer_mode, &rows);
    }

    const KeyedHeaderCtx = struct {
        e: *Emitter,
        row_mode: VisitMode,

        fn entry(self: *KeyedHeaderCtx, _: []const u8, comptime C: type, first: *const C) WriterError!bool {
            try self.e.fieldList(C, first, self.row_mode);
            return false;
        }
    };

    fn KeyedRowsCtx(comptime T: type) type {
        return struct {
            e: *Emitter,
            v: *const T,
            depth: usize,
            outer_mode: VisitMode,
            row_mode: VisitMode,

            fn entry(self: *@This(), name: []const u8, comptime C: type, child: *const C) WriterError!bool {
                try self.e.line(self.depth);
                try self.e.key(name);
                try self.e.w.writeAll(": ");
                var row: KeyedRowCtx(C) = .{ .e = self.e, .row = child, .row_mode = self.row_mode };
                _ = try forEach(T, self.v, self.outer_mode, &row);
                return true;
            }
        };
    }

    fn KeyedRowCtx(comptime C: type) type {
        return struct {
            e: *Emitter,
            row: *const C,
            row_mode: VisitMode,

            fn entry(self: *@This(), _: []const u8, comptime D: type, first: *const D) WriterError!bool {
                var first_cell = true;
                try self.e.cells(D, first, C, self.row, self.row_mode, &first_cell);
                return false;
            }
        };
    }

    fn keyedTableDropped(self: *Emitter, name: ?[]const u8, comptime T: type, v: *const T, depth: usize, outer_mode: VisitMode) WriterError!void {
        const source: KeyedSource(T) = .{ .v = v, .outer_mode = outer_mode };
        if (name) |n| try self.key(n);
        try self.bracket(count(T, v, outer_mode), true);
        const HeaderCtx = struct {
            e: *Emitter,
            source: KeyedSource(T),

            fn entry(h: *@This(), _: []const u8, comptime C: type, first: *const C) WriterError!bool {
                var path: PathBuf = .{};
                try h.e.fieldListDropped(h.source, C, first, &path);
                return false;
            }
        };
        var header: HeaderCtx = .{ .e = self, .source = source };
        _ = try forEach(T, v, outer_mode, &header);
        try self.w.writeByte(':');
        const RowsCtx = struct {
            e: *Emitter,
            source: KeyedSource(T),
            depth: usize,

            fn entry(rc: *@This(), entry_name: []const u8, comptime C: type, child: *const C) WriterError!bool {
                try rc.e.line(rc.depth);
                try rc.e.key(entry_name);
                try rc.e.w.writeAll(": ");
                const FirstRow = struct {
                    e: *Emitter,
                    source: KeyedSource(T),
                    row: *const C,

                    fn entry(fr: *@This(), _: []const u8, comptime D: type, first: *const D) WriterError!bool {
                        var path: PathBuf = .{};
                        var first_cell = true;
                        try fr.e.cellsDropped(fr.source, D, first, C, fr.row, &path, &first_cell);
                        return false;
                    }
                };
                var fr: FirstRow = .{ .e = rc.e, .source = rc.source, .row = child };
                _ = try forEach(T, rc.source.v, rc.source.outer_mode, &fr);
                return true;
            }
        };
        var rows: RowsCtx = .{ .e = self, .source = source, .depth = depth + 1 };
        _ = try forEach(T, v, outer_mode, &rows);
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
