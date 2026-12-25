const std = @import("std");
const wake_loop = @import("wake_loop");
const wake_native = @import("wake_native");

comptime {
    _ = @import("contract_tests.zig");
}

test "wake_native exposes standalone sync primitives without Loop" {
    var mutex: wake_native.Mutex = .{};
    defer mutex.deinit();
    var waiter: wake_native.Waiter = .init;
    defer waiter.deinit();
    mutex.lock();
    try std.testing.expect(!mutex.tryLock());
    mutex.unlock();
    const seen = waiter.generation();
    waiter.signal();
    try std.testing.expect(waiter.waitUntilChange(seen, 100));
}

test "stop applies only to the active run" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    // requestStop while idle must not prevent a subsequent run from executing.
    loop.requestStop();

    const State = struct {
        loop: *wake_loop.Loop,
        fired: bool = false,
        fn onTimer(ctx: ?*anyopaque, _: *wake_loop.Timer) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.fired = true;
            self.loop.requestStop();
        }
    };
    var state: State = .{ .loop = loop };
    var timer: wake_loop.Timer = .{};
    timer.open(loop, &state, State.onTimer);
    defer timer.close();

    try timer.startAt(loop.nowMs());
    try loop.run(.{ .deadline_ms = loop.nowMs() + 2_000 });
    try std.testing.expect(state.fired);
}

test "second concurrent run returns AlreadyRunning" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    try std.testing.expect(loop.enterDrive());
    defer loop.leaveDrive();
    try std.testing.expectError(error.AlreadyRunning, loop.run(.{}));
}

test "condition timeout relocks mutex" {
    var mutex: wake_loop.Mutex = .{};
    defer mutex.deinit();
    var cond: wake_loop.Condition = .init;
    defer cond.deinit();

    mutex.lock();
    defer mutex.unlock();
    try std.testing.expectEqual(wake_loop.Condition.WaitResult.timed_out, cond.waitTimeout(&mutex, 5));
    try std.testing.expect(!mutex.tryLock());
}

test "mutex serializes concurrent updates" {
    const worker_count = 4;
    const iterations = 10_000;
    const Shared = struct {
        mutex: wake_loop.Mutex = .{},
        count: usize = 0,
        value: usize = 0,
        complement: usize = ~@as(usize, 0),
        failed: std.atomic.Value(bool) = .init(false),
    };
    const workerFn = struct {
        fn run(s: *Shared, start: *wake_loop.Waiter, start_gen: wake_loop.Generation) void {
            _ = start.waitUntilChange(start_gen, null);
            for (0..iterations) |_| {
                s.mutex.lock();
                if (s.complement != ~s.value) {
                    s.failed.store(true, .release);
                    s.mutex.unlock();
                    return;
                }
                s.value = s.count;
                s.complement = ~s.value;
                s.count += 1;
                s.mutex.unlock();
            }
        }
    }.run;

    var shared: Shared = .{};
    defer shared.mutex.deinit();
    var start: wake_loop.Waiter = .init;
    defer start.deinit();
    const start_gen = start.generation();

    var threads: [worker_count]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    for (&threads) |*slot| {
        slot.* = try std.Thread.spawn(.{}, workerFn, .{ &shared, &start, start_gen });
        spawned += 1;
    }
    start.broadcast();
    for (threads[0..spawned]) |t| t.join();
    spawned = 0;

    try std.testing.expect(!shared.failed.load(.acquire));
    try std.testing.expectEqual(@as(usize, worker_count * iterations), shared.count);
}

test "timer deadlineMs, reservation accounting, and OOM rollback" {
    const Clock = struct {
        now: u64 = 100,
        fn read(ctx: ?*anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.now;
        }
    };
    var clock: Clock = .{};

    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();
    loop.setClock(&clock, Clock.read);

    const noop = struct {
        fn fire(_: ?*anyopaque, _: *wake_loop.Timer) void {}
    }.fire;

    var t1: wake_loop.Timer = .{};
    t1.open(loop, null, noop);
    defer t1.close();
    var t2: wake_loop.Timer = .{};
    t2.open(loop, null, noop);
    defer t2.close();

    try t1.reserve();
    try t1.reserve();
    try std.testing.expectEqual(@as(usize, 1), loop.unscheduled_reserved_count);

    try t1.startAt(120);
    try std.testing.expectEqual(@as(usize, 0), loop.unscheduled_reserved_count);
    try std.testing.expectEqual(@as(?u64, 120), t1.deadlineMs());
    try std.testing.expectEqual(wake_loop.Loop.NextWake{ .at = 120 }, loop.nextWake());

    // Reserving an already-scheduled timer does not double-count unscheduled reservations.
    try t2.startAt(130);
    try t2.reserve();
    try std.testing.expectEqual(@as(usize, 0), loop.unscheduled_reserved_count);

    // Canceling a reserved heap timer returns its slot to unscheduled_reserved_count.
    try std.testing.expect(t2.cancel());
    try std.testing.expectEqual(@as(usize, 1), loop.unscheduled_reserved_count);
    try std.testing.expectEqual(@as(?u64, null), t2.deadlineMs());

    // Rescheduling a reserved timer consumes the unscheduled slot back.
    try t2.startAt(140);
    try std.testing.expectEqual(@as(usize, 0), loop.unscheduled_reserved_count);

    // Dispatching moves t1 out of the heap back to unscheduled_reserved_count.
    clock.now = 125;
    loop.dispatch(.{});
    try std.testing.expectEqual(@as(usize, 1), loop.unscheduled_reserved_count);
    try std.testing.expectEqual(@as(?u64, null), t1.deadlineMs());
    try std.testing.expectEqual(wake_loop.Loop.NextWake{ .at = 140 }, loop.nextWake());

    t1.close();
    try std.testing.expectEqual(@as(usize, 0), loop.unscheduled_reserved_count);
}

test "dispatch budget leaves remaining ready work queued and ignores stopped state" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    const State = struct {
        order: [4]u8 = @splat(0),
        len: usize = 0,
        fn onNotify(ctx: ?*anyopaque, _: *wake_loop.Notifier) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.order[self.len] = 'N';
            self.len += 1;
        }
        fn onTimer(ctx: ?*anyopaque, _: *wake_loop.Timer) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.order[self.len] = 'T';
            self.len += 1;
        }
    };
    var state: State = .{};
    var notifier: wake_loop.Notifier = .{};
    notifier.open(loop, &state, State.onNotify);
    defer notifier.close();
    var timer: wake_loop.Timer = .{};
    timer.open(loop, &state, State.onTimer);
    defer timer.close();

    try std.testing.expect(loop.enterDrive());
    defer loop.leaveDrive();
    try std.testing.expect(notifier.notify());
    try timer.startAt(loop.nowMs());
    loop.requestStop();

    // External host calling dispatch() after requestStop() still drains ready work instead of stalling on .ready.
    loop.dispatch(.{ .max_callbacks = 1 });
    try std.testing.expectEqual(@as(usize, 1), state.len);
    try std.testing.expectEqual(@as(u8, 'N'), state.order[0]);
    try std.testing.expectEqual(wake_loop.Loop.NextWake.ready, loop.nextWake());

    loop.dispatch(.{ .max_callbacks = 1 });
    try std.testing.expectEqual(@as(usize, 2), state.len);
    try std.testing.expectEqual(@as(u8, 'T'), state.order[1]);
    try std.testing.expectEqual(wake_loop.Loop.NextWake.idle, loop.nextWake());
}
