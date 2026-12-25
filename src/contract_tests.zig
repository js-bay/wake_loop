//! Contract tests covering cross-thread handoff, notifier coalescing, timer ordering, and wake invariants.

const std = @import("std");
const wake_loop = @import("wake_loop");

test "contract: requestStop always wakes and cross-thread notify handoff has no data race" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    const State = struct {
        loop: *wake_loop.Loop,
        calls: std.atomic.Value(usize) = .init(0),
        fn onNotify(ctx: ?*anyopaque, _: *wake_loop.Notifier) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = self.calls.fetchAdd(1, .release);
        }
    };
    var state: State = .{ .loop = loop };
    var notifier: wake_loop.Notifier = .{};
    notifier.open(loop, &state, State.onNotify);
    defer notifier.close();

    var ready: std.atomic.Value(bool) = .init(false);
    var driver_opt: ?std.Thread = try std.Thread.spawn(.{}, struct {
        fn run(l: *wake_loop.Loop, r: *std.atomic.Value(bool)) void {
            r.store(true, .release);
            l.run(.{}) catch unreachable;
        }
    }.run, .{ loop, &ready });
    defer if (driver_opt) |t| {
        loop.requestStop();
        t.join();
    };

    var attempts: usize = 0;
    while (!ready.load(.acquire)) : (attempts += 1) {
        if (attempts >= 2_000_000) return error.TimedOut;
        std.Thread.yield() catch std.atomic.spinLoopHint();
    }
    // Create-thread notify and requestStop while another thread owns the drive session.
    try std.testing.expect(notifier.notify());
    loop.requestStop();

    if (driver_opt) |t| {
        t.join();
        driver_opt = null;
    }
    // Flush any final queued notification if stop won the race before dispatch.
    loop.dispatch(.{});
    try std.testing.expect(state.calls.load(.acquire) >= 1);
}

test "contract: notifier coalesces pending notifications and re-queues again" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    const State = struct {
        calls: usize = 0,
        rearm: bool = true,
        fn onNotify(ctx: ?*anyopaque, n: *wake_loop.Notifier) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (self.rearm) {
                self.rearm = false;
                _ = n.notify();
            }
        }
    };
    var state: State = .{};
    var notifier: wake_loop.Notifier = .{};
    notifier.open(loop, &state, State.onNotify);
    defer notifier.close();

    try std.testing.expect(notifier.notify());
    const gen_after_first = loop.wakeGeneration();
    try std.testing.expect(notifier.notify());
    try std.testing.expectEqual(gen_after_first, loop.wakeGeneration());

    loop.dispatch(.{});
    try std.testing.expectEqual(@as(usize, 1), state.calls);
    try std.testing.expectEqual(wake_loop.Loop.NextWake.ready, loop.nextWake());

    loop.dispatch(.{});
    try std.testing.expectEqual(@as(usize, 2), state.calls);
    try std.testing.expectEqual(wake_loop.Loop.NextWake.idle, loop.nextWake());
}

test "contract: notifier callback may close and clear itself safely" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    const State = struct {
        calls: usize = 0,
        fn onNotify(ctx: ?*anyopaque, n: *wake_loop.Notifier) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            n.close();
        }
    };
    var state: State = .{};
    var notifier: wake_loop.Notifier = .{};
    notifier.open(loop, &state, State.onNotify);
    defer notifier.close();

    try std.testing.expect(notifier.notify());
    loop.dispatch(.{});
    try std.testing.expectEqual(@as(usize, 1), state.calls);
    try std.testing.expect(!notifier.notify());
    try std.testing.expectEqual(wake_loop.Loop.NextWake.idle, loop.nextWake());
}

test "contract: equal timer deadlines fire in FIFO schedule order" {
    const Clock = struct {
        now: u64 = 10,
        fn read(ctx: ?*anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.now;
        }
    };
    var clock: Clock = .{};
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();
    loop.setClock(&clock, Clock.read);

    const Log = struct {
        items: [4]u8 = @splat(0),
        len: usize = 0,
    };
    const Entry = struct {
        log: *Log,
        id: u8,
        fn fire(ctx: ?*anyopaque, _: *wake_loop.Timer) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.log.items[self.log.len] = self.id;
            self.log.len += 1;
        }
    };
    var log: Log = .{};
    var entries: [4]Entry = .{
        .{ .log = &log, .id = 1 },
        .{ .log = &log, .id = 2 },
        .{ .log = &log, .id = 3 },
        .{ .log = &log, .id = 4 },
    };
    var timers: [4]wake_loop.Timer = @splat(.{});
    for (&timers, &entries) |*t, *e| t.open(loop, e, Entry.fire);
    defer for (&timers) |*t| t.close();

    for (&timers) |*t| try t.startAt(50);
    // Cancel timer 2 and confirm order stays 1, 3, 4.
    try std.testing.expect(timers[1].cancel());
    clock.now = 50;
    loop.dispatch(.{});
    try std.testing.expectEqual(@as(usize, 3), log.len);
    try std.testing.expectEqualSlices(u8, &.{ 1, 3, 4 }, log.items[0..3]);
}

test "contract: waiter accepts large timeout without overflow or panic" {
    var waiter: wake_loop.Waiter = .init;
    defer waiter.deinit();
    const seen = waiter.generation();
    var worker = try std.Thread.spawn(.{}, struct {
        fn run(w: *wake_loop.Waiter) void {
            wake_loop.sleepMs(5);
            w.signal();
        }
    }.run, .{&waiter});
    defer worker.join();
    try std.testing.expect(waiter.waitUntilChange(seen, std.math.maxInt(u64)));
}
