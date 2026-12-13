//! Conformance runner for the SPEC vector files (SPEC section 7.1).
//!
//! Each case runs against a fresh `Arena` or `Pool(i32)` created with the
//! caller's allocator. A case whose arguments a `usize` or `u32` cannot hold
//! (negative numbers, or numbers too large for the target) is skipped, as SPEC
//! section 7.1 allows, and reported by name with the reason.

const std = @import("std");
const terasering = @import("terasering");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Outcome = union(enum) {
    passed,
    skipped: []const u8,
    failed: []const u8,
};

pub const CaseResult = struct {
    name: []const u8,
    outcome: Outcome,
};

pub const Report = struct {
    suite: []const u8,
    results: []const CaseResult,
    /// Owns the parsed JSON, the case names and the messages.
    strings: std.heap.ArenaAllocator,

    pub fn deinit(self: *Report) void {
        self.strings.deinit();
    }

    pub fn countOf(self: Report, comptime tag: std.meta.Tag(Outcome)) usize {
        var n: usize = 0;
        for (self.results) |r| {
            if (r.outcome == tag) n += 1;
        }
        return n;
    }

    pub fn write(self: Report, w: *std.Io.Writer, label: []const u8) std.Io.Writer.Error!void {
        try w.print("{s} ({s}): {d} passed, {d} skipped, {d} failed\n", .{
            label,
            self.suite,
            self.countOf(.passed),
            self.countOf(.skipped),
            self.countOf(.failed),
        });
        for (self.results) |r| switch (r.outcome) {
            .passed => try w.print("  PASS {s}\n", .{r.name}),
            .skipped => |why| try w.print("  SKIP {s}: {s}\n", .{ r.name, why }),
            .failed => |why| try w.print("  FAIL {s}: {s}\n", .{ r.name, why }),
        };
    }
};

pub const RunError = Allocator.Error || std.json.ParseError(std.json.Scanner) || error{MalformedVectorFile};

/// Runs every case of one vector file. `gpa` backs the allocators under test
/// and the report.
pub fn run(gpa: Allocator, json_bytes: []const u8) RunError!Report {
    var strings: std.heap.ArenaAllocator = .init(gpa);
    errdefer strings.deinit();
    const a = strings.allocator();

    const root = try std.json.parseFromSliceLeaky(Value, a, json_bytes, .{});
    if (root != .object) return error.MalformedVectorFile;
    const suite_value = root.object.get("suite") orelse return error.MalformedVectorFile;
    const cases_value = root.object.get("cases") orelse return error.MalformedVectorFile;
    if (suite_value != .string or cases_value != .array) return error.MalformedVectorFile;
    const suite: Suite = if (std.mem.eql(u8, suite_value.string, "arena"))
        .arena
    else if (std.mem.eql(u8, suite_value.string, "pool"))
        .pool
    else
        return error.MalformedVectorFile;

    const cases = cases_value.array.items;
    const results = try a.alloc(CaseResult, cases.len);
    for (cases, results) |case_value, *result| {
        if (case_value != .object) return error.MalformedVectorFile;
        const case = case_value.object;
        const name_value = case.get("name") orelse return error.MalformedVectorFile;
        if (name_value != .string) return error.MalformedVectorFile;
        var ctx: Ctx = .{ .a = a, .gpa = gpa };
        result.* = .{ .name = name_value.string, .outcome = runCase(&ctx, suite, case) };
    }
    return .{ .suite = suite_value.string, .results = results, .strings = strings };
}

const Suite = enum { arena, pool };

const Ctx = struct {
    /// Report strings.
    a: Allocator,
    /// Backing allocator for the arena or pool under test.
    gpa: Allocator,
    message: []const u8 = "",
    skip_reason: ?[]const u8 = null,

    fn fail(ctx: *Ctx, comptime fmt: []const u8, args: anytype) error{CaseFailed} {
        ctx.message = std.fmt.allocPrint(ctx.a, fmt, args) catch "(out of memory while formatting the failure)";
        return error.CaseFailed;
    }

    fn skip(ctx: *Ctx, comptime fmt: []const u8, args: anytype) error{CaseSkipped} {
        ctx.skip_reason = std.fmt.allocPrint(ctx.a, fmt, args) catch "(out of memory while formatting the reason)";
        return error.CaseSkipped;
    }
};

const CaseError = error{ CaseFailed, CaseSkipped };

fn runCase(ctx: *Ctx, suite: Suite, case: ObjectMap) Outcome {
    const result = switch (suite) {
        .arena => runArenaCase(ctx, case),
        .pool => runPoolCase(ctx, case),
    };
    if (result) |_| {
        return .passed;
    } else |err| switch (err) {
        error.CaseFailed => return .{ .failed = ctx.message },
        error.CaseSkipped => return .{ .skipped = ctx.skip_reason.? },
    }
}

/// The result of one op, in the shape of the vector `expect` objects.
const Actual = union(enum) {
    err: []const u8,
    ok,
    offset: u64,
    value: i64,
    handle: terasering.Handle,
};

fn actualOf(result: anytype) Actual {
    const R = @typeInfo(@TypeOf(result)).error_union.payload;
    if (result) |v| {
        return switch (R) {
            void => .ok,
            usize => .{ .offset = v },
            terasering.Handle => .{ .handle = v },
            i32 => .{ .value = v },
            else => @compileError("unexpected result type " ++ @typeName(R)),
        };
    } else |e| return .{ .err = @errorName(e) };
}

fn checkExpect(ctx: *Ctx, op_index: usize, op: ObjectMap, actual: Actual) CaseError!void {
    const expect_value = op.get("expect") orelse return ctx.fail("op {d} has no expect", .{op_index});
    if (expect_value != .object) return ctx.fail("op {d}: expect is not an object", .{op_index});
    const expect = expect_value.object;
    if (expect.get("error")) |e| {
        if (e != .string) return ctx.fail("op {d}: expect.error is not a string", .{op_index});
        if (actual == .err and std.mem.eql(u8, actual.err, e.string)) return;
        return ctx.fail("op {d}: expected error {s}, got {f}", .{ op_index, e.string, fmtActual(actual) });
    }
    if (expect.get("ok")) |_| {
        if (actual == .ok) return;
        return ctx.fail("op {d}: expected ok, got {f}", .{ op_index, fmtActual(actual) });
    }
    if (expect.get("offset")) |v| {
        const want = try intOf(ctx, v, "expect.offset");
        if (actual == .offset and actual.offset == want) return;
        return ctx.fail("op {d}: expected offset {d}, got {f}", .{ op_index, want, fmtActual(actual) });
    }
    if (expect.get("value")) |v| {
        const want = try intOf(ctx, v, "expect.value");
        if (actual == .value and actual.value == want) return;
        return ctx.fail("op {d}: expected value {d}, got {f}", .{ op_index, want, fmtActual(actual) });
    }
    if (expect.get("handle")) |v| {
        const want = try literalHandle(ctx, v);
        if (actual == .handle and std.meta.eql(actual.handle, want)) return;
        return ctx.fail("op {d}: expected handle ({d}, {d}), got {f}", .{ op_index, want.index, want.generation, fmtActual(actual) });
    }
    return ctx.fail("op {d}: expect has no known field", .{op_index});
}

fn fmtActual(actual: Actual) std.fmt.Alt(Actual, formatActual) {
    return .{ .data = actual };
}

fn formatActual(actual: Actual, w: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (actual) {
        .err => |e| try w.print("error {s}", .{e}),
        .ok => try w.writeAll("ok"),
        .offset => |v| try w.print("offset {d}", .{v}),
        .value => |v| try w.print("value {d}", .{v}),
        .handle => |h| try w.print("handle ({d}, {d})", .{ h.index, h.generation }),
    }
}

/// Every vector number as an `i128`, wide enough for any `u64`. `std.json`
/// gives `.integer` (i64) when the number fits and `.number_string` when it
/// does not.
fn intOf(ctx: *Ctx, v: Value, what: []const u8) error{CaseFailed}!i128 {
    return switch (v) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i128, s, 10) catch
            ctx.fail("{s} = {s} is not an integer that fits in i128", .{ what, s }),
        else => ctx.fail("{s} is not an integer", .{what}),
    };
}

fn intField(ctx: *Ctx, obj: ObjectMap, field: []const u8) error{CaseFailed}!i128 {
    const v = obj.get(field) orelse return ctx.fail("missing field {s}", .{field});
    return intOf(ctx, v, field);
}

/// Converts a vector argument to the port's unsigned argument type. A value
/// the type cannot hold skips the case (SPEC section 7.1).
fn unsignedArg(ctx: *Ctx, comptime T: type, obj: ObjectMap, field: []const u8) CaseError!T {
    const i = try intField(ctx, obj, field);
    return std.math.cast(T, i) orelse ctx.skip(
        "argument {s} = {d} cannot be represented by {s}",
        .{ field, i, @typeName(T) },
    );
}

fn literalHandle(ctx: *Ctx, v: Value) CaseError!terasering.Handle {
    if (v != .object) return ctx.fail("handle is not an object", .{});
    return .{
        .index = try unsignedArg(ctx, u32, v.object, "index"),
        .generation = try unsignedArg(ctx, u32, v.object, "generation"),
    };
}

fn opsOf(ctx: *Ctx, case: ObjectMap) error{CaseFailed}![]const Value {
    const ops = case.get("ops") orelse return ctx.fail("case has neither ops nor create_error", .{});
    if (ops != .array or ops.array.items.len == 0) return ctx.fail("ops is not a non-empty list", .{});
    for (ops.array.items) |op| {
        if (op != .object) return ctx.fail("an op is not an object", .{});
    }
    return ops.array.items;
}

fn opName(ctx: *Ctx, op: ObjectMap) error{CaseFailed}![]const u8 {
    const v = op.get("op") orelse return ctx.fail("op without an op field", .{});
    if (v != .string) return ctx.fail("op field is not a string", .{});
    return v.string;
}

fn createError(ctx: *Ctx, case: ObjectMap) error{CaseFailed}!?[]const u8 {
    const v = case.get("create_error") orelse return null;
    if (v != .string) return ctx.fail("create_error is not a string", .{});
    return v.string;
}

fn checkCreateError(ctx: *Ctx, want: []const u8, result: anytype) error{CaseFailed}!void {
    if (result) |created| {
        var owned = created;
        owned.deinit();
        return ctx.fail("expected create error {s}, but create succeeded", .{want});
    } else |e| {
        if (!std.mem.eql(u8, @errorName(e), want)) {
            return ctx.fail("expected create error {s}, got {s}", .{ want, @errorName(e) });
        }
    }
}

/// Every argument of a case is converted before the first op runs, so a case
/// is either run in full or skipped in full.
fn prescan(ctx: *Ctx, case: ObjectMap, ops: []const Value) CaseError!void {
    for (ops) |op_value| {
        const op = op_value.object;
        for ([_][]const u8{ "size", "align" }) |field| {
            if (op.get(field) != null) _ = try unsignedArg(ctx, usize, op, field);
        }
        if (op.get("handle")) |h| {
            if (h == .object) _ = try literalHandle(ctx, h);
        }
        if (op.get("expect")) |e| {
            if (e == .object) {
                if (e.object.get("handle")) |h| _ = try literalHandle(ctx, h);
            }
        }
    }
    _ = case;
}

fn runArenaCase(ctx: *Ctx, case: ObjectMap) CaseError!void {
    const capacity = try unsignedArg(ctx, usize, case, "capacity");
    if (try createError(ctx, case)) |want| {
        return checkCreateError(ctx, want, terasering.Arena.create(ctx.gpa, capacity));
    }
    const ops = try opsOf(ctx, case);
    try prescan(ctx, case, ops);

    var arena = terasering.Arena.create(ctx.gpa, capacity) catch |e|
        return ctx.fail("create({d}) failed with {s}", .{ capacity, @errorName(e) });
    defer arena.deinit();

    for (ops, 0..) |op_value, i| {
        const op = op_value.object;
        const name = try opName(ctx, op);
        const actual: Actual = if (std.mem.eql(u8, name, "alloc"))
            actualOf(arena.alloc(
                try unsignedArg(ctx, usize, op, "size"),
                try unsignedArg(ctx, usize, op, "align"),
            ))
        else if (std.mem.eql(u8, name, "reset")) blk: {
            arena.reset();
            break :blk .ok;
        } else if (std.mem.eql(u8, name, "used"))
            .{ .value = @intCast(arena.used()) }
        else
            return ctx.fail("op {d}: unknown arena op {s}", .{ i, name });
        try checkExpect(ctx, i, op, actual);
    }
}

const Binding = struct { name: []const u8, handle: terasering.Handle };

fn runPoolCase(ctx: *Ctx, case: ObjectMap) CaseError!void {
    const IntPool = terasering.Pool(i32);
    const capacity = try unsignedArg(ctx, usize, case, "capacity");
    if (try createError(ctx, case)) |want| {
        return checkCreateError(ctx, want, IntPool.create(ctx.gpa, capacity));
    }
    const ops = try opsOf(ctx, case);
    try prescan(ctx, case, ops);

    var pool = IntPool.create(ctx.gpa, capacity) catch |e|
        return ctx.fail("create({d}) failed with {s}", .{ capacity, @errorName(e) });
    defer pool.deinit();

    var bindings: std.ArrayList(Binding) = .empty;
    // Bindings live in the report arena, freed with the report.

    for (ops, 0..) |op_value, i| {
        const op = op_value.object;
        const name = try opName(ctx, op);
        const actual: Actual = if (std.mem.eql(u8, name, "allocate"))
            actualOf(pool.allocate(try elementValue(ctx, op)))
        else if (std.mem.eql(u8, name, "free"))
            actualOf(pool.free(try handleArg(ctx, op, bindings.items)))
        else if (std.mem.eql(u8, name, "get"))
            actualOf(pool.get(try handleArg(ctx, op, bindings.items)))
        else if (std.mem.eql(u8, name, "set"))
            actualOf(pool.set(try handleArg(ctx, op, bindings.items), try elementValue(ctx, op)))
        else if (std.mem.eql(u8, name, "count"))
            .{ .value = @intCast(pool.count()) }
        else if (std.mem.eql(u8, name, "reset")) blk: {
            pool.reset();
            break :blk .ok;
        } else return ctx.fail("op {d}: unknown pool op {s}", .{ i, name });

        try checkExpect(ctx, i, op, actual);

        if (op.get("as")) |as| {
            if (as != .string) return ctx.fail("op {d}: as is not a string", .{i});
            if (actual != .handle) return ctx.fail("op {d}: as given but the op returned no handle", .{i});
            bindings.append(ctx.a, .{ .name = as.string, .handle = actual.handle }) catch
                return ctx.fail("out of memory while binding a handle", .{});
        }
    }
}

fn elementValue(ctx: *Ctx, op: ObjectMap) error{CaseFailed}!i32 {
    const i = try intField(ctx, op, "value");
    return std.math.cast(i32, i) orelse ctx.fail("value {d} does not fit in i32 (SPEC 7.1)", .{i});
}

fn handleArg(ctx: *Ctx, op: ObjectMap, bindings: []const Binding) CaseError!terasering.Handle {
    const v = op.get("handle") orelse return ctx.fail("op without a handle", .{});
    switch (v) {
        .string => |name| {
            var i = bindings.len;
            while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, bindings[i].name, name)) return bindings[i].handle;
            }
            return ctx.fail("handle name {s} was never bound", .{name});
        },
        else => return literalHandle(ctx, v),
    }
}

// Tests

const testing = std.testing;

const arena_vectors = @embedFile("vectors/arena.json");
const pool_vectors = @embedFile("vectors/pool.json");
const arena_additions = @embedFile("proposed-vectors/arena-additions.json");
const pool_additions = @embedFile("proposed-vectors/pool-additions.json");

/// Cases skipped because `usize` cannot hold a negative argument, plus, on a
/// target with a 32-bit `usize`, the cases with values above 4294967295.
const usize_is_32 = @bitSizeOf(usize) <= 32;
const arena_skips = [_][]const u8{
    "negative capacity is rejected at creation",
    "negative size and negative align are invalid",
} ++ if (usize_is_32) [_][]const u8{"a request larger than the capacity is Full and changes nothing"} else [_][]const u8{};
const pool_skips = [_][]const u8{
    "negative capacity is rejected at creation",
} ++ if (usize_is_32) [_][]const u8{"capacity above 4294967295 is rejected at creation"} else [_][]const u8{};

fn expectConformance(json_bytes: []const u8, expected_skips: []const []const u8, min_cases: usize) !void {
    var report = try run(testing.allocator, json_bytes);
    defer report.deinit();
    for (report.results) |r| switch (r.outcome) {
        .failed => |why| {
            std.log.err("{s}: {s}", .{ r.name, why });
            return error.TestUnexpectedResult;
        },
        else => {},
    };
    try testing.expect(report.results.len >= min_cases);
    try testing.expectEqual(expected_skips.len, report.countOf(.skipped));
    for (expected_skips) |name| {
        const found = for (report.results) |r| {
            if (r.outcome == .skipped and std.mem.eql(u8, r.name, name)) break true;
        } else false;
        try testing.expect(found);
    }
}

test "vectors/arena.json: every case passes or is a documented skip" {
    try expectConformance(arena_vectors, &arena_skips, 16);
}

test "vectors/pool.json: every case passes or is a documented skip" {
    try expectConformance(pool_vectors, &pool_skips, 17);
}

test "proposed-vectors/arena-additions.json" {
    try expectConformance(arena_additions, &arena_skips, 8);
}

test "proposed-vectors/pool-additions.json" {
    try expectConformance(pool_additions, &pool_skips, 9);
}

test "the runner reports a wrong expectation as a failure" {
    const wrong =
        \\{"suite": "pool", "cases": [
        \\  {"name": "wrong generation", "capacity": 1, "ops": [
        \\    {"op": "allocate", "value": 1, "expect": {"handle": {"index": 0, "generation": 1}}}]},
        \\  {"name": "wrong error", "capacity": 1, "ops": [
        \\    {"op": "get", "handle": {"index": 5, "generation": 0}, "expect": {"error": "Stale"}}]},
        \\  {"name": "right", "capacity": 1, "ops": [
        \\    {"op": "count", "expect": {"value": 0}}]}
        \\]}
    ;
    var report = try run(testing.allocator, wrong);
    defer report.deinit();
    try testing.expectEqual(2, report.countOf(.failed));
    try testing.expectEqual(1, report.countOf(.passed));
}

test "the runner skips an argument usize cannot hold and runs the rest" {
    const json =
        \\{"suite": "arena", "cases": [
        \\  {"name": "neg", "capacity": 8, "ops": [
        \\    {"op": "alloc", "size": 1, "align": 1, "expect": {"offset": 0}},
        \\    {"op": "alloc", "size": -1, "align": 1, "expect": {"error": "InvalidArgument"}}]},
        \\  {"name": "big", "capacity": 8, "ops": [
        \\    {"op": "alloc", "size": 9007199254740991, "align": 1, "expect": {"error": "Full"}}]}
        \\]}
    ;
    var report = try run(testing.allocator, json);
    defer report.deinit();
    try testing.expect(report.results[0].outcome == .skipped);
    // 9007199254740991 fits only in a 64-bit usize; on 32 bits the case skips.
    if (@bitSizeOf(usize) == 64) try testing.expect(report.results[1].outcome == .passed);
}

test "the runner reads numbers above i64 as u64 or wider" {
    // 18446744073709551615 does not fit in i64, so std.json gives a
    // number_string. It fits in a 64-bit usize: the case runs.
    const json =
        \\{"suite": "arena", "cases": [
        \\  {"name": "u64 max", "capacity": 8, "ops": [
        \\    {"op": "alloc", "size": 18446744073709551615, "align": 1, "expect": {"error": "Full"}}]},
        \\  {"name": "above u64", "capacity": 8, "ops": [
        \\    {"op": "alloc", "size": 18446744073709551616, "align": 1, "expect": {"error": "Full"}}]}
        \\]}
    ;
    var report = try run(testing.allocator, json);
    defer report.deinit();
    if (@bitSizeOf(usize) == 64) try testing.expect(report.results[0].outcome == .passed);
    try testing.expect(report.results[1].outcome == .skipped);
}

test "a handle in expect that u32 cannot hold skips the case before any op runs" {
    const json =
        \\{"suite": "pool", "cases": [
        \\  {"name": "big expected handle", "capacity": 1, "ops": [
        \\    {"op": "count", "expect": {"value": 99}},
        \\    {"op": "allocate", "value": 1, "expect": {"handle": {"index": 4294967296, "generation": 0}}}]}
        \\]}
    ;
    var report = try run(testing.allocator, json);
    defer report.deinit();
    // If op 0 ran, its wrong expectation would make the case fail.
    try testing.expect(report.results[0].outcome == .skipped);
}
