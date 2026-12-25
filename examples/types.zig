//! The types the example CLI works with. Each one is an ordinary Zig declaration; the CLI
//! writes its schema, validates JSON against it, and converts JSON through it to canonical
//! JSON or to TOON.
const codec = @import("codec");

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
    vars: codec.Map([]const u8),
};

/// What a command-line tool might print for an agent: counts up front, a short table of items,
/// and what to run next. In TOON the items take one line each, with the keys stated once.
pub const Issues = struct {
    repo: []const u8,
    open: u32,
    closed: u32,
    items: []const struct {
        number: u32,
        title: []const u8,
        state: enum { open, closed },
        author: []const u8,
    },
    next: []const []const u8,
};

/// Every layout TOON chooses between. Which one a field gets can depend on the values:
/// `vehicles` is a table only while every vehicle has a dock or none has; `shapes` only while
/// its shapes have the same keys; `matrix` only while its rows have the same keys, in any
/// order.
pub const Fleet = struct {
    pub const Point = struct { x: f64, y: f64 };

    pub const Vehicle = struct {
        id: u32,
        name: []const u8,
        at: Point,
        dock: ?Point,
        note: ?[]const u8,
    };

    vehicles: []const Vehicle,
    depots: codec.Map(Point),
    route: struct { from: Point, to: Point },
    matrix: codec.Map(codec.Map(f64)),
    shapes: []const Drawing.Shape,
    grid: []const []const i32,
    notes: []const ?[]const u8,
};

/// Fields that are left out when null. Members are rows of one table only while they have the
/// same fields present.
pub const Crew = struct {
    pub const Member = struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        name: []const u8,
        callsign: ?[]const u8,
        home: ?Fleet.Point,
    };

    members: []const Member,
    by_role: codec.Map(Member),
};

/// A list whose rows leave out what they do not have: an open session has no `closed_ms`, and
/// `effort` is not always set. Written as it is, the rows have different keys, so TOON cannot
/// make a table of them. With `ToonOptions.tabular_nulls = .fill_cells` every row has every
/// key; with `.drop_null_columns` columns that are null in every row are also dropped.
pub const Sessions = struct {
    pub const Session = struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        id: []const u8,
        state: enum { open, closed },
        release: []const u8,
        effort: ?enum { low, medium, high },
        started_ms: u64,
        closed_ms: ?u64,
    };

    sessions: []const Session,
};

/// Two shapes that look like a keyed table to the type alone, and are one only while every
/// field holds an object. `Tail` has nothing but optional scalars, left out when null. `Span`
/// has two optional structs: `from` and `to` are rows of one table while both are set, and
/// plain `null`s when neither is.
pub const Tail = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    pub const Mark = struct { seq: u64, at_ms: u64 };
    pub const Span = struct { from: ?Mark, to: ?Mark };

    cursor: ?u64,
    head_seq: ?u64,
    label: ?[]const u8,
    span: ?Span,
    lag: ?struct {
        pub const json_schema = .{ .require_nullable_fields = false };
        rows: ?u32,
        bytes: ?u64,
    },
};

/// Exercises table-scoped `tabular_nulls` and `omit_empty_slices`: nullable required and
/// non-required columns, a nested struct whose leaves may all be null, empty slices in
/// structs/rows/maps, an empty string, a union with differing optional payload fields,
/// an all-null row slice, and a keyed pair of structs with differing optional fields.
pub const Jobs = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    pub const Meta = struct {
        host: ?[]const u8,
        zone: ?[]const u8,
    };

    pub const Job = struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        id: []const u8,
        status: enum { queued, running, done },
        owner: ?[]const u8,
        meta: Meta,
        artifacts: []const []const u8,
    };

    pub const Step = union(enum) {
        build: struct {
            pub const json_schema = .{ .require_nullable_fields = false };
            name: []const u8,
            target: ?[]const u8,
        },
        deploy: struct {
            pub const json_schema = .{ .require_nullable_fields = false };
            name: []const u8,
            region: ?[]const u8,
        },
    };

    pub const Blank = struct {
        a: ?u32,
        b: ?[]const u8,
    };

    pub const Endpoints = struct {
        primary: struct {
            host: []const u8,
            tls_note: ?[]const u8,
        },
        backup: struct {
            host: []const u8,
            proxy_note: ?[]const u8,
        },
    };

    project: []const u8,
    note: ?[]const u8,
    jobs: []const Job,
    steps: []const Step,
    blanks: []const Blank,
    warnings: []const []const u8,
    tags: ?[]const []const u8,
    buckets: codec.Map([]const u32),
    endpoints: ?Endpoints,
};

/// Shapes with no fields of their own. The proof harness uses them to run arbitrary JSON
/// documents, such as the JSONTestSuite corpus, through the decoder.
pub const Strings = []const []const u8;
pub const Numbers = []const f64;
pub const Integers = []const i64;
pub const Flags = []const ?bool;
pub const Grid = []const []const f64;
pub const Dict = codec.Map([]const u8);

pub const Entry = struct { name: []const u8, Type: type, portable: bool };

/// `portable` means the default schema is inside the subset that Anthropic, OpenAI and Gemini
/// strict modes all accept.
pub const all = [_]Entry{
    .{ .name = "review", .Type = Review, .portable = true },
    .{ .name = "drawing", .Type = Drawing, .portable = true },
    .{ .name = "order", .Type = Order, .portable = true },
    .{ .name = "tree", .Type = Tree, .portable = false },
    .{ .name = "env", .Type = Env, .portable = false },
    .{ .name = "issues", .Type = Issues, .portable = true },
    .{ .name = "fleet", .Type = Fleet, .portable = false },
    .{ .name = "crew", .Type = Crew, .portable = false },
    .{ .name = "sessions", .Type = Sessions, .portable = false },
    .{ .name = "tail", .Type = Tail, .portable = false },
    .{ .name = "jobs", .Type = Jobs, .portable = false },
    .{ .name = "strings", .Type = Strings, .portable = false },
    .{ .name = "numbers", .Type = Numbers, .portable = false },
    .{ .name = "integers", .Type = Integers, .portable = false },
    .{ .name = "flags", .Type = Flags, .portable = false },
    .{ .name = "grid", .Type = Grid, .portable = false },
    .{ .name = "dict", .Type = Dict, .portable = false },
};
