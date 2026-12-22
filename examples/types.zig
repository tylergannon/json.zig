//! The types the example CLI works with. Each one is an ordinary Zig declaration; the CLI
//! writes its schema, validates JSON against it, and converts JSON through it.
const json = @import("json");

/// A code review verdict: enums, a bounded list, optional text, integers and a float.
pub const Review = struct {
    pub const json_schema = .{
        .description = "The outcome of reviewing one change",
        .fields = .{
            .confidence = .{ .description = "Between 0 and 1" },
            .findings = .{ .max_items = 20 },
        },
    };

    pub const Finding = struct {
        file: []const u8,
        line: u32,
        severity: enum { note, warning, blocker },
        message: []const u8,
        suggestion: ?[]const u8,
    };

    verdict: enum { accept, revise, reject },
    confidence: f64,
    findings: []const Finding,
    summary: []const u8,
};

/// A tagged union inside a struct, with an optional second union.
pub const Drawing = struct {
    pub const Shape = union(enum) {
        rect: struct { width: f64, height: f64 },
        circle: struct { radius: f64 },
        label: struct { text: []const u8 },
    };

    name: []const u8,
    shape: Shape,
    outline: ?Shape,
};

/// Fixed-size arrays, wide and narrow integers, nested structs and a union with its own
/// discriminator key.
pub const Order = struct {
    pub const Payment = union(enum) {
        pub const json_schema = .{ .discriminator = "method" };
        card: struct { last4: []const u8 },
        invoice: struct { net_days: u16 },
    };

    id: u64,
    items: []const struct { sku: []const u8, quantity: u16, unit_price: f64 },
    box_cm: [3]f64,
    payment: Payment,
    gift_note: ?[]const u8,
};

/// A recursive type. Its schema needs `$defs`, which Anthropic rejects.
pub const Tree = struct {
    name: []const u8,
    children: []const Tree,
};

/// A string-keyed map. Its schema needs `additionalProperties` with a schema, which only
/// Gemini accepts.
pub const Env = struct {
    vars: json.Map([]const u8),
};

/// Shapes with no fields of their own. The proof harness uses them to run arbitrary JSON
/// documents, such as the JSONTestSuite corpus, through the decoder.
pub const Strings = []const []const u8;
pub const Numbers = []const f64;
pub const Integers = []const i64;
pub const Flags = []const ?bool;
pub const Grid = []const []const f64;
pub const Dict = json.Map([]const u8);

pub const Entry = struct { name: []const u8, Type: type, portable: bool };

/// `portable` means the default schema is inside the subset that Anthropic, OpenAI and Gemini
/// strict modes all accept.
pub const all = [_]Entry{
    .{ .name = "review", .Type = Review, .portable = true },
    .{ .name = "drawing", .Type = Drawing, .portable = true },
    .{ .name = "order", .Type = Order, .portable = true },
    .{ .name = "tree", .Type = Tree, .portable = false },
    .{ .name = "env", .Type = Env, .portable = false },
    .{ .name = "strings", .Type = Strings, .portable = false },
    .{ .name = "numbers", .Type = Numbers, .portable = false },
    .{ .name = "integers", .Type = Integers, .portable = false },
    .{ .name = "flags", .Type = Flags, .portable = false },
    .{ .name = "grid", .Type = Grid, .portable = false },
    .{ .name = "dict", .Type = Dict, .portable = false },
};
