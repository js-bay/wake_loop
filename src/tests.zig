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

test "timer startAt OOM preserves existing schedule" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    const loop = try wake_loop.Loop.create(failing.allocator());
    defer loop.destroy();

    const noop = struct {
        fn fire(_: ?*anyopaque, _: *wake_loop.Timer) void {}
    }.fire;

    var t1: wake_loop.Timer = .{};
    t1.open(loop, null, noop);
    defer t1.close();
    try t1.startAt(50);

    // Fill the current heap capacity so the next startAt forces a reallocation.
    const cap = loop.timer_heap.capacity;
    try std.testing.expectEqual(@as(usize, 8), cap);
    const extra = try std.testing.allocator.alloc(wake_loop.Timer, cap);
    defer std.testing.allocator.free(extra);
    @memset(extra, .{});
    for (extra) |*t| t.open(loop, null, noop);
    defer for (extra) |*t| t.close();

    var used: usize = 1;
    var idx: usize = 0;
    while (used < cap) : ({
        used += 1;
        idx += 1;
    }) {
        try extra[idx].startAt(60 + @as(u64, idx));
    }

    // Next startAt must fail with OutOfMemory without corrupting existing timers or unscheduled_reserved_count.
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, extra[idx].startAt(10));
    try std.testing.expect(!extra[idx].isActive());
    try std.testing.expectEqual(@as(?u64, 50), t1.deadlineMs());
    try std.testing.expectEqual(wake_loop.Loop.NextWake{ .at = 50 }, loop.nextWake());

    // After allowing the growth, capacity must double cleanly to 16 (not triple).
    failing.fail_index = std.math.maxInt(usize);
    try extra[idx].startAt(10);
    try std.testing.expectEqual(@as(usize, 16), loop.timer_heap.capacity);
}

test "nested enterDrive and leaveDrive across two loops preserve TLS owner" {
    const loop_a = try wake_loop.Loop.create(std.testing.allocator);
    defer loop_a.destroy();
    const loop_b = try wake_loop.Loop.create(std.testing.allocator);
    defer loop_b.destroy();

    try std.testing.expect(loop_a.enterDrive());
    defer loop_a.leaveDrive();

    try std.testing.expect(loop_b.enterDrive());
    loop_b.leaveDrive();

    // loop_a must still be the active driving loop (on targets with TLS wake-skip enabled).
    var n: wake_loop.Notifier = .{};
    const noop = struct {
        fn fire(_: ?*anyopaque, _: *wake_loop.Notifier) void {}
    }.fire;
    n.open(loop_a, null, noop);
    defer n.close();
    const before = loop_a.wakeGeneration();
    try std.testing.expect(n.notify());
    if (@import("builtin").abi != .android) {
        try std.testing.expectEqual(before, loop_a.wakeGeneration());
    }
    loop_a.dispatch(.{});
}

test "dispatch skips first callback when max_ms is already exhausted" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    const Clock = struct {
        now: u64 = 100,
        calls: usize = 0,
        fn read(ctx: ?*anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            // First read (turn_started) returns 100; subsequent read advances past max_ms=1.
            if (self.calls >= 2) self.now = 105;
            return self.now;
        }
    };
    const Counter = struct {
        fires: usize = 0,
        fn onNotify(ctx: ?*anyopaque, _: *wake_loop.Notifier) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.fires += 1;
        }
    };
    var clock: Clock = .{};
    loop.setClock(&clock, Clock.read);
    var counter: Counter = .{};
    var n: wake_loop.Notifier = .{};
    n.open(loop, &counter, Counter.onNotify);
    defer n.close();

    try std.testing.expect(n.notify());
    loop.dispatch(.{ .max_ms = 1 });
    try std.testing.expectEqual(@as(usize, 0), counter.fires);
    try std.testing.expectEqual(wake_loop.Loop.NextWake.ready, loop.nextWake());
}

test "run makes forward progress even when custom clock ticks past max_ms before first callback" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    const Clock = struct {
        now: u64 = 100,
        fn read(ctx: ?*anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const cur = self.now;
            self.now += 1;
            return cur;
        }
    };
    const Stopper = struct {
        loop: *wake_loop.Loop,
        fires: usize = 0,
        fn onNotify(ctx: ?*anyopaque, _: *wake_loop.Notifier) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.fires += 1;
            self.loop.requestStop();
        }
    };
    var clock: Clock = .{};
    loop.setClock(&clock, Clock.read);
    var stopper: Stopper = .{ .loop = loop };
    var n: wake_loop.Notifier = .{};
    n.open(loop, &stopper, Stopper.onNotify);
    defer n.close();

    try std.testing.expect(n.notify());
    try loop.run(.{ .dispatch = .{ .max_ms = 1 } });
    try std.testing.expectEqual(@as(usize, 1), stopper.fires);
}

test "waiter signal with concurrent newer-generation waiter wakes older waiter" {
    var waiter: wake_loop.Waiter = .init;
    defer waiter.deinit();

    const gen0 = waiter.generation();
    const Shared = struct {
        waiter: *wake_loop.Waiter,
        gen_old: wake_loop.Generation,
        gen_new: wake_loop.Generation = @fromBackingInt(0),
        a_entered: std.atomic.Value(bool) = .init(false),
        a_woke_by_gen: std.atomic.Value(bool) = .init(false),
        b_entered: std.atomic.Value(bool) = .init(false),
        fn waiterA(self: *@This()) void {
            self.a_entered.store(true, .release);
            self.a_woke_by_gen.store(self.waiter.waitUntilChange(self.gen_old, 2_000), .release);
        }
        fn waiterB(self: *@This()) void {
            self.b_entered.store(true, .release);
            _ = self.waiter.waitUntilChange(self.gen_new, 200);
        }
    };
    var shared: Shared = .{ .waiter = &waiter, .gen_old = gen0 };
    const ta = try std.Thread.spawn(.{}, Shared.waiterA, .{&shared});
    errdefer {
        waiter.broadcast();
        ta.join();
    }
    while (!shared.a_entered.load(.acquire)) std.Thread.yield() catch {};
    wake_loop.sleepMs(5);

    // Advance generation while A is sleeping on gen0, then enqueue B on gen1 before waking.
    waiter.signal();
    shared.gen_new = waiter.generation();
    try std.testing.expect(gen0 != shared.gen_new);

    const tb = try std.Thread.spawn(.{}, Shared.waiterB, .{&shared});
    while (!shared.b_entered.load(.acquire)) std.Thread.yield() catch {};
    wake_loop.sleepMs(5);
    waiter.signal();
    ta.join();
    tb.join();
    try std.testing.expect(shared.a_woke_by_gen.load(.acquire));
}

test "run rejects zero budgets and reentrant run inside dispatch callback" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    try std.testing.expectError(error.InvalidBudget, loop.run(.{ .dispatch = .{ .max_callbacks = 0 } }));
    try std.testing.expectError(error.InvalidBudget, loop.run(.{ .dispatch = .{ .max_ms = 0 } }));

    const State = struct {
        loop: *wake_loop.Loop,
        reentrant_err: ?anyerror = null,
        fn onNotify(ctx: ?*anyopaque, _: *wake_loop.Notifier) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.loop.run(.{})) |_| {} else |err| self.reentrant_err = err;
        }
    };
    var state: State = .{ .loop = loop };
    var notifier: wake_loop.Notifier = .{};
    notifier.open(loop, &state, State.onNotify);
    defer notifier.close();

    _ = notifier.notify();
    loop.dispatch(.{});
    try std.testing.expectEqual(@as(?anyerror, error.AlreadyRunning), state.reentrant_err);
}

test "condition broadcast wakes all waiting threads" {
    const waiter_count = 3;
    const Shared = struct {
        mutex: wake_loop.Mutex = .{},
        cond: wake_loop.Condition = .init,
        ready: bool = false,
        waiting: std.atomic.Value(usize) = .init(0),
        woken: std.atomic.Value(usize) = .init(0),
    };
    var shared: Shared = .{};
    defer shared.mutex.deinit();
    defer shared.cond.deinit();

    var threads: [waiter_count]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    for (&threads) |*slot| {
        slot.* = try std.Thread.spawn(.{}, struct {
            fn run(s: *Shared) void {
                s.mutex.lock();
                defer s.mutex.unlock();
                _ = s.waiting.fetchAdd(1, .release);
                while (!s.ready) s.cond.wait(&s.mutex);
                _ = s.woken.fetchAdd(1, .release);
            }
        }.run, .{&shared});
        spawned += 1;
    }

    var attempts: usize = 0;
    while (shared.waiting.load(.acquire) < waiter_count) : (attempts += 1) {
        if (attempts >= 2_000_000) return error.TimedOut;
        std.Thread.yield() catch std.atomic.spinLoopHint();
    }
    shared.mutex.lock();
    shared.ready = true;
    shared.cond.broadcast();
    shared.mutex.unlock();

    for (threads[0..spawned]) |t| t.join();
    spawned = 0;
    try std.testing.expectEqual(@as(usize, waiter_count), shared.woken.load(.acquire));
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
