//! Microbenchmarks for `wake_loop` notifier coalescing, timer scheduling, and dispatch throughput.

const std = @import("std");
const wake_loop = @import("wake_loop");

const ops_count: usize = 200_000;

fn printRow(name: []const u8, ops: usize, elapsed_ms: u64, wake_delta: u32) void {
    const ops_per_ms = if (elapsed_ms == 0) ops else ops / @as(usize, @intCast(elapsed_ms));
    std.debug.print("{s}: ops={d} elapsed_ms={d} ops_per_ms~={d} wake_delta={d}\n", .{
        name,
        ops,
        elapsed_ms,
        ops_per_ms,
        wake_delta,
    });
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
        const start = wake_loop.monotonicMs();
        for (0..ops_count) |_| {
            _ = notifier.notify();
        }
        const elapsed = wake_loop.monotonicMs() - start;
        const after_gen: u32 = @backingInt(loop.wakeGeneration());
        printRow("notifier_coalesce_idle", ops_count, elapsed, after_gen -% before_gen);
        loop.dispatch(.{});
    }

    {
        if (!loop.enterDrive()) return error.AlreadyRunning;
        defer loop.leaveDrive();
        const before_gen: u32 = @backingInt(loop.wakeGeneration());
        const start = wake_loop.monotonicMs();
        for (0..ops_count) |i| {
            _ = notifier.notify();
            loop.dispatch(.{});
            if (i % 10_000 == 0) std.mem.doNotOptimizeAway(i);
        }
        const elapsed = wake_loop.monotonicMs() - start;
        const after_gen: u32 = @backingInt(loop.wakeGeneration());
        printRow("notifier_drive_wake_skip", ops_count, elapsed, after_gen -% before_gen);
    }

    {
        const before_gen: u32 = @backingInt(loop.wakeGeneration());
        const start = wake_loop.monotonicMs();
        for (0..ops_count) |i| {
            try timer.startAt(1_000_000_000 + @as(u64, i));
        }
        const elapsed = wake_loop.monotonicMs() - start;
        const after_gen: u32 = @backingInt(loop.wakeGeneration());
        printRow("timer_reschedule_reserved", ops_count, elapsed, after_gen -% before_gen);
        _ = timer.cancel();
    }
}
