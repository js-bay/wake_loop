//! Host documentation generator and drift checker for `wake_loop`.
//!
//! Reflects public declarations from `src/root.zig` at compile time and embeds tested `examples/*.zig` files into `README.md`.

const std = @import("std");
const wake_loop = @import("wake_loop");
const build_meta = @import("build_meta");

const DocRow = struct {
    name: []const u8,
    signature: []const u8,
    summary: []const u8,
};

const top_level_docs = [_]DocRow{
    .{ .name = "Loop", .signature = "struct", .summary = "Host-driven event loop owning timers, pending notifiers, clock, and waiter" },
    .{ .name = "Notifier", .signature = "struct", .summary = "Allocation-free cross-thread coalescing notification handle" },
    .{ .name = "Timer", .signature = "struct", .summary = "One-shot timer stored in the loop's shared min-heap" },
    .{ .name = "Waiter", .signature = "struct", .summary = "Generation-counted native wait primitive (futex / Darwin cond / Win32 SRW)" },
    .{ .name = "Generation", .signature = "enum(u32)", .summary = "Opaque wrapping equality-only generation token" },
    .{ .name = "Mutex", .signature = "type", .summary = "Native blocking mutex (os_unfair_lock / pthread / SRWLOCK / OpenHarmony SDK pthread)" },
    .{ .name = "Condition", .signature = "struct", .summary = "Condition variable built on `Waiter` and `Mutex`" },
    .{ .name = "monotonicMs", .signature = "fn () u64", .summary = "Monotonic millisecond timestamp matching the default `Loop.nowMs`" },
    .{ .name = "sleepMs", .signature = "fn (milliseconds: u64) void", .summary = "Sleeps the calling thread for at least `milliseconds`" },
};

const loop_docs = [_]DocRow{
    .{ .name = "NextWake", .signature = "union(enum)", .summary = "Result of `nextWake()`: `.ready`, `.at: u64`, or `.idle`" },
    .{ .name = "DispatchOptions", .signature = "struct", .summary = "Optional callback count (`max_callbacks`) and time (`max_ms`) budgets" },
    .{ .name = "RunOptions", .signature = "struct", .summary = "Optional `deadline_ms` and `dispatch` budgets for blocking `run()`" },
    .{ .name = "RunError", .signature = "error{AlreadyRunning, InvalidBudget}", .summary = "Errors returned by `Loop.run()`" },
    .{ .name = "create", .signature = "fn (allocator) error{OutOfMemory}!*Loop", .summary = "Allocates a new `Loop` instance" },
    .{ .name = "destroy", .signature = "fn (self: *Loop) void", .summary = "Detaches handles and frees the loop (must be idle, not inside a callback)" },
    .{ .name = "setClock", .signature = "fn (self: *Loop, ctx, now) void", .summary = "Installs or clears a custom monotonic clock" },
    .{ .name = "nowMs", .signature = "fn (self: *const Loop) u64", .summary = "Reads the active clock in milliseconds" },
    .{ .name = "enterDrive", .signature = "fn (self: *Loop) bool", .summary = "Marks this thread as driving the loop for an external wait loop" },
    .{ .name = "leaveDrive", .signature = "fn (self: *Loop) void", .summary = "Ends a drive session opened by `enterDrive`" },
    .{ .name = "requestStop", .signature = "fn (self: *Loop) void", .summary = "Thread-safe stop request for `run()`; always wakes waiters" },
    .{ .name = "wake", .signature = "fn (self: *Loop) void", .summary = "Signals the loop waiter" },
    .{ .name = "wakeGeneration", .signature = "fn (self: *Loop) Generation", .summary = "Snapshots the current waiter generation before checking predicates" },
    .{ .name = "waitForWake", .signature = "fn (self: *Loop, seen: Generation, timeout_ms: ?u64) bool", .summary = "Waits for a wake generation change or timeout" },
    .{ .name = "dispatch", .signature = "fn (self: *Loop, options: DispatchOptions) void", .summary = "Dispatches ready notifiers (before due timers) within budgets" },
    .{ .name = "nextWake", .signature = "fn (self: *Loop) NextWake", .summary = "Returns `.ready`, `.at`, or `.idle`" },
    .{ .name = "run", .signature = "fn (self: *Loop, options: RunOptions) RunError!void", .summary = "Blocks until `requestStop()` or `deadline_ms`" },
};

const notifier_docs = [_]DocRow{
    .{ .name = "open", .signature = "fn (self, loop, ctx, cb) void", .summary = "Registers a closed notifier on `loop`" },
    .{ .name = "notify", .signature = "fn (self) bool", .summary = "Thread-safe coalescing wake signal while alive" },
    .{ .name = "close", .signature = "fn (self) void", .summary = "Detaches after all senders have stopped" },
};

const timer_docs = [_]DocRow{
    .{ .name = "Error", .signature = "error{Closed, OutOfMemory}", .summary = "Errors returned by `reserve`, `startAt`, `startAfter`" },
    .{ .name = "open", .signature = "fn (self, loop, ctx, cb) void", .summary = "Registers a closed timer on `loop`" },
    .{ .name = "reserve", .signature = "fn (self) Error!void", .summary = "Reserves heap capacity until `close`" },
    .{ .name = "startAt", .signature = "fn (self, deadline_ms: u64) Error!void", .summary = "Schedules a one-shot callback at `deadline_ms`" },
    .{ .name = "startAfter", .signature = "fn (self, delay_ms: u64) Error!void", .summary = "Schedules a one-shot callback `delay_ms` from `nowMs()`" },
    .{ .name = "cancel", .signature = "fn (self) bool", .summary = "Removes a pending or ready schedule" },
    .{ .name = "close", .signature = "fn (self) void", .summary = "Cancels and detaches the timer" },
    .{ .name = "isActive", .signature = "fn (self) bool", .summary = "True while scheduled or ready" },
    .{ .name = "deadlineMs", .signature = "fn (self) ?u64", .summary = "Active deadline or `null`" },
};

const waiter_docs = [_]DocRow{
    .{ .name = "init", .signature = "Waiter", .summary = "Default-initialized waiter value" },
    .{ .name = "deinit", .signature = "fn (self) void", .summary = "Releases native waiter resources" },
    .{ .name = "generation", .signature = "fn (self) Generation", .summary = "Current wrapping 32-bit generation" },
    .{ .name = "signal", .signature = "fn (self) void", .summary = "Wakes at least one waiting thread" },
    .{ .name = "broadcast", .signature = "fn (self) void", .summary = "Wakes all waiting threads" },
    .{ .name = "waitUntilChange", .signature = "fn (self, expected: Generation, timeout_ms: ?u64) bool", .summary = "Waits for generation change or timeout" },
};

const condition_docs = [_]DocRow{
    .{ .name = "WaitResult", .signature = "enum { notified, timed_out }", .summary = "Return value of `waitTimeout`" },
    .{ .name = "init", .signature = "Condition", .summary = "Default-initialized condition value" },
    .{ .name = "deinit", .signature = "fn (self) void", .summary = "Releases native condition resources" },
    .{ .name = "signal", .signature = "fn (self) void", .summary = "Wakes at least one waiting thread" },
    .{ .name = "broadcast", .signature = "fn (self) void", .summary = "Wakes all waiting threads" },
    .{ .name = "wait", .signature = "fn (self, mutex: *Mutex) void", .summary = "Unlocks, waits, and relocks `mutex`" },
    .{ .name = "waitTimeout", .signature = "fn (self, mutex: *Mutex, timeout_ms: ?u64) WaitResult", .summary = "Timed wait that relocks `mutex` before returning" },
};

fn comptimeVerifyDecls(comptime T: type, comptime rows: []const DocRow) void {
    const info = @typeInfo(T);
    const decl_names = switch (info) {
        .@"struct" => |s| s.decl_names,
        else => @compileError("expected struct type"),
    };
    if (decl_names.len != rows.len) {
        @compileError(std.fmt.comptimePrint(
            "{s} has {d} pub decls, but docgen lists {d}",
            .{ @typeName(T), decl_names.len, rows.len },
        ));
    }
    for (decl_names) |decl_name| {
        var found = false;
        for (rows) |row| {
            if (std.mem.eql(u8, row.name, decl_name)) {
                found = true;
                break;
            }
        }
        if (!found) {
            @compileError("undocumented public declaration in " ++ @typeName(T) ++ ": " ++ decl_name);
        }
    }
    for (rows) |row| {
        if (!@hasDecl(T, row.name)) {
            @compileError("documented declaration missing from " ++ @typeName(T) ++ ": " ++ row.name);
        }
    }
}

comptime {
    @setEvalBranchQuota(10_000);
    comptimeVerifyDecls(wake_loop, &top_level_docs);
    comptimeVerifyDecls(wake_loop.Loop, &loop_docs);
    comptimeVerifyDecls(wake_loop.Notifier, &notifier_docs);
    comptimeVerifyDecls(wake_loop.Timer, &timer_docs);
    comptimeVerifyDecls(wake_loop.Waiter, &waiter_docs);
    comptimeVerifyDecls(wake_loop.Condition, &condition_docs);
}

fn renderTable(writer: anytype, rows: []const DocRow) !void {
    try writer.writeAll("| Name | Signature | Summary |\n| --- | --- | --- |\n");
    for (rows) |row| {
        try writer.print("| `{s}` | `{s}` | {s} |\n", .{ row.name, row.signature, row.summary });
    }
}

fn renderBuildSteps(writer: anytype) !void {
    try writer.writeAll("| Command | Purpose |\n| --- | --- |\n");
    for (build_meta.build_steps) |entry| {
        const sep = std.mem.indexOfScalar(u8, entry, '\t') orelse continue;
        try writer.print("| `{s}` | {s} |\n", .{ entry[0..sep], entry[sep + 1 ..] });
    }
}

fn stripCr(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var lines = std.mem.splitScalar(u8, input, '\n');
    var first = true;
    while (lines.next()) |raw_line| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        try out.writer.writeAll(std.mem.trimEnd(u8, raw_line, "\r"));
    }
    return try out.toOwnedSlice();
}

fn renderExample(io: std.Io, allocator: std.mem.Allocator, writer: anytype, rel_path: []const u8) !void {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, rel_path, allocator, .limited(64 * 1024));
    defer allocator.free(raw);
    const src = try stripCr(allocator, raw);
    defer allocator.free(src);
    try writer.print("```zig\n{s}", .{src});
    if (src.len == 0 or src[src.len - 1] != '\n') try writer.writeByte('\n');
    try writer.writeAll("```\n");
}

fn generateReadme(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    const template = try std.Io.Dir.cwd().readFileAlloc(io, "docs/README.template.md", allocator, .limited(256 * 1024));
    defer allocator.free(template);

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    var lines = std.mem.splitScalar(u8, template, '\n');
    var first = true;
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!first) try w.writeByte('\n');
        first = false;
        if (std.mem.eql(u8, line, "{{TOP_LEVEL_API}}")) {
            try renderTable(w, &top_level_docs);
        } else if (std.mem.eql(u8, line, "{{LOOP_API}}")) {
            try renderTable(w, &loop_docs);
        } else if (std.mem.eql(u8, line, "{{NOTIFIER_API}}")) {
            try renderTable(w, &notifier_docs);
        } else if (std.mem.eql(u8, line, "{{TIMER_API}}")) {
            try renderTable(w, &timer_docs);
        } else if (std.mem.eql(u8, line, "{{WAITER_API}}")) {
            try renderTable(w, &waiter_docs);
        } else if (std.mem.eql(u8, line, "{{CONDITION_API}}")) {
            try renderTable(w, &condition_docs);
        } else if (std.mem.eql(u8, line, "{{BUILD_STEPS}}")) {
            try renderBuildSteps(w);
        } else if (std.mem.startsWith(u8, line, "{{EXAMPLE:") and std.mem.endsWith(u8, line, "}}")) {
            const path = line["{{EXAMPLE:".len .. line.len - 2];
            try renderExample(io, allocator, w, path);
        } else if (std.mem.indexOf(u8, line, "{{VERSION}}") != null or std.mem.indexOf(u8, line, "{{MIN_ZIG}}") != null or std.mem.indexOf(u8, line, "{{PKG_NAME}}") != null) {
            const s1 = try std.mem.replaceOwned(u8, allocator, line, "{{VERSION}}", build_meta.pkg_version);
            defer allocator.free(s1);
            const s2 = try std.mem.replaceOwned(u8, allocator, s1, "{{MIN_ZIG}}", build_meta.min_zig_version);
            defer allocator.free(s2);
            const s3 = try std.mem.replaceOwned(u8, allocator, s2, "{{PKG_NAME}}", build_meta.pkg_name);
            defer allocator.free(s3);
            try w.writeAll(s3);
        } else {
            try w.writeAll(line);
        }
    }
    return try out.toOwnedSlice();
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    const check_only = args.len > 1 and std.mem.eql(u8, args[1], "--check");

    const generated = try generateReadme(init.io, allocator);
    if (check_only) {
        const existing_raw = std.Io.Dir.cwd().readFileAlloc(init.io, "README.md", allocator, .limited(512 * 1024)) catch {
            std.debug.print("README.md is missing; run `zig build docs`\n", .{});
            return error.ReadmeOutOfDate;
        };
        const existing = try stripCr(allocator, existing_raw);
        if (!std.mem.eql(u8, existing, generated)) {
            std.debug.print("README.md is out of date; run `zig build docs`\n", .{});
            return error.ReadmeOutOfDate;
        }
        return;
    }
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = "README.md", .data = generated });
}

test "docgen reflects public API tables" {
    try std.testing.expectEqual(@as(usize, 9), top_level_docs.len);
    try std.testing.expectEqual(@as(usize, 17), loop_docs.len);
    try std.testing.expectEqual(@as(usize, 3), notifier_docs.len);
    try std.testing.expectEqual(@as(usize, 9), timer_docs.len);
    try std.testing.expectEqual(@as(usize, 6), waiter_docs.len);
    try std.testing.expectEqual(@as(usize, 7), condition_docs.len);
}
