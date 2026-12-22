//! Closed JSON Schema writer with `$defs`/`$ref` for recursive types and `SchemaOptions`.
//!
//! The default output stays inside the JSON Schema subset that the strict structured-output
//! modes of Anthropic, OpenAI and Gemini all accept:
//! - unions and optionals use `anyOf` (never `oneOf`), with no sibling `type`/`properties`;
//! - union discriminators are single-value `enum`s (Gemini does not document `const`);
//! - `$ref` has no sibling keywords (a recursive root is `$ref` plus `$defs` only);
//! - numeric and array-length keywords (`minimum`, `maximum`, `minItems`, `maxItems`) are
//!   off by default and described in `description` instead (see `SchemaOptions`).
const std = @import("std");
const meta = @import("meta.zig");
const encode = @import("encode.zig");

const WriterError = std.Io.Writer.Error;

pub fn writeSchema(comptime T: type, comptime info: meta.TypeInfo, writer: *std.Io.Writer, options: meta.SchemaOptions) WriterError!void {
    try writer.writeByte('{');
    if (comptime info.defName(T)) |name| {
        try writer.writeAll("\"$ref\":\"#/$defs/");
        try writer.writeAll(name);
        try writer.writeByte('"');
    } else {
        try writeSchemaBody(T, info, null, null, writer, options);
    }
    if (comptime info.defs.len > 0) {
        try writer.writeAll(",\"$defs\":{");
        inline for (info.defs, 0..) |entry, i| {
            if (i != 0) try writer.writeByte(',');
            try encode.writeValidatedJsonString(writer, entry.name);
            try writer.writeAll(":{");
            try writeSchemaBody(entry.Type, info, null, null, writer, options);
            try writer.writeByte('}');
        }
        try writer.writeByte('}');
    }
    try writer.writeByte('}');
}

fn writeDesc(writer: *std.Io.Writer, comptime desc: ?[]const u8) WriterError!void {
    if (comptime desc) |d| {
        try writer.writeAll("\"description\":");
        try encode.writeValidatedJsonString(writer, d);
        try writer.writeByte(',');
    }
}

/// Writes `desc`, followed by `hint` when `with_hint` is set. A hint states in prose a
/// constraint whose keyword was left out of the schema.
fn writeDescHint(writer: *std.Io.Writer, comptime desc: ?[]const u8, comptime hint: ?[]const u8, with_hint: bool) WriterError!void {
    if (comptime hint) |h| {
        if (with_hint) return writeDesc(writer, comptime if (desc) |d| joinSentences(d, h) else h);
    }
    return writeDesc(writer, desc);
}

fn joinSentences(comptime desc: []const u8, comptime hint: []const u8) []const u8 {
    if (desc.len == 0) return hint;
    return switch (desc[desc.len - 1]) {
        '.', '!', '?', ':', ';' => desc ++ " " ++ hint,
        else => desc ++ ". " ++ hint,
    };
}

/// Range hint for integers. `i64` is what a reader assumes of a JSON integer, so it gets none.
fn intHint(comptime T: type) ?[]const u8 {
    if (T == i64) return null;
    return std.fmt.comptimePrint("Integer from {d} to {d}.", .{ std.math.minInt(T), std.math.maxInt(T) });
}

fn writeRef(writer: *std.Io.Writer, comptime name: []const u8) WriterError!void {
    try writer.writeAll("{\"$ref\":\"#/$defs/");
    try writer.writeAll(name);
    try writer.writeAll("\"}");
}

fn writeNode(comptime T: type, comptime info: meta.TypeInfo, comptime field_desc: ?[]const u8, comptime max_items: ?usize, writer: *std.Io.Writer, options: meta.SchemaOptions) WriterError!void {
    if (comptime info.defName(T)) |name| {
        if (comptime field_desc) |d| {
            // OpenAI strict mode rejects keywords next to `$ref`, so a described reference
            // is wrapped in a one-branch `anyOf`.
            try writer.writeAll("{\"description\":");
            try encode.writeValidatedJsonString(writer, d);
            try writer.writeAll(",\"anyOf\":[");
            try writeRef(writer, name);
            try writer.writeAll("]}");
        } else {
            try writeRef(writer, name);
        }
        return;
    }
    try writer.writeByte('{');
    try writeSchemaBody(T, info, field_desc, max_items, writer, options);
    try writer.writeByte('}');
}

fn writeUnionArms(comptime U: type, comptime info: meta.TypeInfo, writer: *std.Io.Writer, options: meta.SchemaOptions) WriterError!void {
    const um = comptime meta.unionMeta(U);
    const u = @typeInfo(U).@"union";
    inline for (u.field_names, u.field_types, 0..) |arm_name, Arm, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeByte('{');
        try writeStructBody(Arm, info, um.discriminator, arm_name, null, writer, options);
        try writer.writeByte('}');
    }
}

fn writeStructBody(comptime S: type, comptime info: meta.TypeInfo, comptime disc_key: ?[]const u8, comptime disc_val: ?[]const u8, comptime extra_desc: ?[]const u8, writer: *std.Io.Writer, options: meta.SchemaOptions) WriterError!void {
    comptime @setEvalBranchQuota(200_000);
    const sm = comptime meta.structMeta(S);
    const s = @typeInfo(S).@"struct";
    try writeDesc(writer, extra_desc orelse sm.description);
    try writer.writeAll("\"type\":\"object\",\"properties\":{");
    var first_prop = true;
    if (comptime disc_key) |dk| {
        try encode.writeValidatedJsonString(writer, dk);
        try writer.writeAll(":{\"type\":\"string\",\"enum\":[");
        try encode.writeValidatedJsonString(writer, disc_val.?);
        try writer.writeAll("]}");
        first_prop = false;
    }
    inline for (s.field_names, s.field_types, 0..) |fname, F, i| {
        if (!first_prop) try writer.writeByte(',');
        first_prop = false;
        try encode.writeValidatedJsonString(writer, fname);
        try writer.writeByte(':');
        try writeNode(F, info, sm.fields[i].description, sm.fields[i].max_items, writer, options);
    }
    try writer.writeAll("},\"required\":[");
    var first_req = true;
    if (comptime disc_key) |dk| {
        try encode.writeValidatedJsonString(writer, dk);
        first_req = false;
    }
    inline for (sm.fields) |fm| {
        if (comptime fm.required) {
            if (!first_req) try writer.writeByte(',');
            first_req = false;
            try encode.writeValidatedJsonString(writer, fm.name);
        }
    }
    try writer.writeAll("],\"additionalProperties\":false");
}

fn writeSchemaBody(comptime T: type, comptime info: meta.TypeInfo, comptime field_desc: ?[]const u8, comptime max_items: ?usize, writer: *std.Io.Writer, options: meta.SchemaOptions) WriterError!void {
    switch (@typeInfo(T)) {
        .bool => {
            try writeDesc(writer, field_desc);
            try writer.writeAll("\"type\":\"boolean\"");
        },
        .int => {
            try writeDescHint(writer, field_desc, comptime intHint(T), !options.emit_integer_bounds);
            try writer.writeAll("\"type\":\"integer\"");
            if (options.emit_integer_bounds) {
                try writer.print(",\"minimum\":{d},\"maximum\":{d}", .{ std.math.minInt(T), std.math.maxInt(T) });
            }
        },
        .float => {
            try writeDesc(writer, field_desc);
            try writer.writeAll("\"type\":\"number\"");
        },
        .@"enum" => |e| {
            try writeDesc(writer, field_desc orelse comptime meta.enumMeta(T).description);
            try writer.writeAll("\"type\":\"string\",\"enum\":[");
            inline for (e.field_names, 0..) |ename, i| {
                if (i != 0) try writer.writeByte(',');
                try encode.writeValidatedJsonString(writer, ename);
            }
            try writer.writeByte(']');
        },
        .optional => |o| {
            // An optional inline union shares one `anyOf` with its arms, which keeps
            // nesting and grammar size down.
            if (comptime @typeInfo(o.child) == .@"union" and info.defName(o.child) == null) {
                try writeDesc(writer, field_desc orelse comptime meta.unionMeta(o.child).description);
                try writer.writeAll("\"anyOf\":[");
                try writeUnionArms(o.child, info, writer, options);
            } else {
                try writeDesc(writer, field_desc);
                try writer.writeAll("\"anyOf\":[");
                try writeNode(o.child, info, null, max_items, writer, options);
            }
            try writer.writeAll(",{\"type\":\"null\"}]");
        },
        .pointer => |p| {
            if (comptime meta.isText(T)) {
                try writeDesc(writer, field_desc);
                try writer.writeAll("\"type\":\"string\"");
                return;
            }
            const hint = comptime if (max_items) |lim| std.fmt.comptimePrint("At most {d} items.", .{lim}) else null;
            try writeDescHint(writer, field_desc, hint, !options.emit_max_items);
            try writer.writeAll("\"type\":\"array\",\"items\":");
            try writeNode(p.child, info, null, null, writer, options);
            if (comptime max_items) |lim| {
                if (options.emit_max_items) try writer.print(",\"maxItems\":{d}", .{lim});
            }
        },
        .array => |a| {
            const hint = comptime std.fmt.comptimePrint("Exactly {d} items.", .{a.len});
            try writeDescHint(writer, field_desc, hint, !options.emit_array_lengths);
            try writer.writeAll("\"type\":\"array\",\"items\":");
            try writeNode(a.child, info, null, null, writer, options);
            if (options.emit_array_lengths) {
                try writer.print(",\"minItems\":{d},\"maxItems\":{d}", .{ a.len, a.len });
            }
        },
        .@"struct" => {
            if (comptime meta.isMap(T)) {
                try writeDesc(writer, field_desc);
                try writer.writeAll("\"type\":\"object\",\"additionalProperties\":");
                try writeNode(T.Value, info, null, null, writer, options);
            } else {
                try writeStructBody(T, info, null, null, field_desc, writer, options);
            }
        },
        .@"union" => {
            // `anyOf`, not `oneOf`: Anthropic and OpenAI strict modes reject `oneOf`. Each arm
            // pins the discriminator to its own name, so the arms stay mutually exclusive.
            try writeDesc(writer, field_desc orelse comptime meta.unionMeta(T).description);
            try writer.writeAll("\"anyOf\":[");
            try writeUnionArms(T, info, writer, options);
            try writer.writeByte(']');
        },
        else => unreachable,
    }
}
