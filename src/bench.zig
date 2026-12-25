//! Microbenchmarks for `wake_loop` notifier coalescing, timer scheduling, and dispatch throughput.

const std = @import("std");
const builtin = @import("builtin");
const wake_loop = @import("wake_loop");

const ops_count: usize = 200_000;

extern "c" fn clock_gettime(clock: c_int, now: *std.c.timespec) c_int;
extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn QueryPerformanceFrequency(freq: *i64) callconv(.winapi) std.os.windows.BOOL;

fn nowNs() ?u64 {
    if (comptime builtin.os.tag == .windows) {
        var counter: i64 = 0;
        var freq: i64 = 0;
        if (@backingInt(QueryPerformanceCounter(&counter)) == 0 or @backingInt(QueryPerformanceFrequency(&freq)) == 0 or freq <= 0) return null;
        const c: u128 = @intCast(counter);
        const f: u128 = @intCast(freq);
        return @intCast((c * 1_000_000_000) / f);
    }
    if (comptime builtin.os.tag == .linux) {
        var ts: std.os.linux.timespec = undefined;
        if (std.os.linux.clock_gettime(.MONOTONIC, &ts) != 0) return null;
        return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
    }
    var ts: std.c.timespec = undefined;
    if (clock_gettime(@backingInt(std.c.CLOCK.MONOTONIC), &ts) != 0) return null;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn printRow(name: []const u8, ops: usize, elapsed_ns: ?u64, wake_delta: u32) void {
    if (elapsed_ns) |ns| {
        if (ns > 0) {
            const ns_per_op = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(ops));
            std.debug.print("{s}: ops={d} elapsed_ns={d} ns_per_op={d:.1} wake_delta={d}\n", .{
                name,
                ops,
                ns,
                ns_per_op,
                wake_delta,
            });
            return;
        }
    }
    std.debug.print("{s}: ops={d} elapsed_ns=unmeasurable wake_delta={d}\n", .{ name, ops, wake_delta });
}

fn noopNotify(_: ?*anyopaque, _: *wake_loop.Notifier) void {}
fn noopTimer(_: ?*anyopaque, _: *wake_loop.Timer) void {}

pub fn main() !void {
    const loop = try wake_loop.Loop.create(std.heap.page_allocator);
    defer loop.destroy();

    var notifier: wake_loop.Notifier = .{};
    notifier.open(loop, null, noopNotify);
    defer notifier.close();

    var timer: wake_loop.Timer = .{};
    timer.open(loop, null, noopTimer);
    defer timer.close();
    try timer.reserve();

    {
        const before_gen: u32 = @backingInt(loop.wakeGeneration());
        const start = nowNs();
        for (0..ops_count) |_| {
            _ = notifier.notify();
        }
        const end = nowNs();
        const elapsed = if (start != null and end != null and end.? >= start.?) end.? - start.? else null;
        const after_gen: u32 = @backingInt(loop.wakeGeneration());
        printRow("notifier_coalesce_idle", ops_count, elapsed, after_gen -% before_gen);
        loop.dispatch(.{});
    }

    {
        if (!loop.enterDrive()) return error.AlreadyRunning;
        defer loop.leaveDrive();
        const before_gen: u32 = @backingInt(loop.wakeGeneration());
        const start = nowNs();
        for (0..ops_count) |i| {
            _ = notifier.notify();
            loop.dispatch(.{});
            if (i % 10_000 == 0) std.mem.doNotOptimizeAway(i);
        }
        const end = nowNs();
        const elapsed = if (start != null and end != null and end.? >= start.?) end.? - start.? else null;
        const after_gen: u32 = @backingInt(loop.wakeGeneration());
        printRow("notifier_drive_wake_skip", ops_count, elapsed, after_gen -% before_gen);
    }

    {
        const before_gen: u32 = @backingInt(loop.wakeGeneration());
        const start = nowNs();
        for (0..ops_count) |i| {
            try timer.startAt(1_000_000_000 + @as(u64, i));
        }
        const end = nowNs();
        const elapsed = if (start != null and end != null and end.? >= start.?) end.? - start.? else null;
        const after_gen: u32 = @backingInt(loop.wakeGeneration());
        printRow("timer_reschedule_reserved", ops_count, elapsed, after_gen -% before_gen);
        _ = timer.cancel();
    }
}
