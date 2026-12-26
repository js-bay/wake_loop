//! Microbenchmarks for `wake_loop` hot paths with contrast baselines.
//!
//! `wake_delta` tracks `Waiter.generation` increments (not OS wake syscalls when no waiter is sleeping).

const std = @import("std");
const builtin = @import("builtin");
const wake_loop = @import("wake_loop");

const ops_count: usize = 200_000;
const warmup_target_ns: u64 = 80_000_000;
const trial_count: usize = 5;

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

fn elapsedNs(start: ?u64, end: ?u64) ?u64 {
    const s = start orelse return null;
    const e = end orelse return null;
    return if (e >= s) e - s else null;
}

fn medianNs(samples: *[trial_count]u64) u64 {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return samples[trial_count / 2];
}

fn printRow(name: []const u8, ops: usize, elapsed_ns: ?u64, wake_delta: u32) void {
    if (elapsed_ns) |ns| {
        if (ns > 0) {
            const ns_per_op = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(ops));
            const mops = (@as(f64, @floatFromInt(ops)) * 1_000.0) / @as(f64, @floatFromInt(ns));
            std.debug.print("{s:32} ops={d:7} elapsed_ns={d:10} ns/op={d:7.2} Mops/s={d:7.2} wake_delta={d}\n", .{
                name,
                ops,
                ns,
                ns_per_op,
                mops,
                wake_delta,
            });
            return;
        }
    }
    std.debug.print("{s:32} ops={d:7} elapsed_ns=unmeasurable wake_delta={d}\n", .{ name, ops, wake_delta });
}

fn noopNotify(_: ?*anyopaque, _: *wake_loop.Notifier) void {}
fn noopTimer(_: ?*anyopaque, _: *wake_loop.Timer) void {}

// Keep call targets un-inlined so LLVM does not constant-fold loop bodies.
fn benchNotify(n: *wake_loop.Notifier) bool {
    return n.notify();
}

fn benchTimerStartAt(t: *wake_loop.Timer, deadline_ms: u64) u8 {
    t.startAt(deadline_ms) catch return 1;
    return 0;
}

fn benchTimerCancel(t: *wake_loop.Timer) bool {
    return t.cancel();
}

fn benchDispatch(l: *wake_loop.Loop) void {
    l.dispatch(.{});
}

fn benchMutexRoundtrip(m: *wake_loop.Mutex, acc: *u64) void {
    m.lock();
    acc.* +%= 1;
    std.mem.doNotOptimizeAway(acc.*);
    m.unlock();
}

fn benchWaiterSignal(w: *wake_loop.Waiter) void {
    w.signal();
}

fn benchWaiterGeneration(w: *wake_loop.Waiter) u32 {
    return @backingInt(w.generation());
}

pub fn main() !void {
    std.debug.print("target={s}-{s} optimize=ReleaseFast ops={d} trials={d} (median)\n", .{
        @tagName(builtin.cpu.arch),
        @tagName(builtin.os.tag),
        ops_count,
        trial_count,
    });

    const loop = try wake_loop.Loop.create(std.heap.page_allocator);
    defer loop.destroy();

    var notifier: wake_loop.Notifier = .{};
    notifier.open(loop, null, noopNotify);
    defer notifier.close();

    var timer: wake_loop.Timer = .{};
    timer.open(loop, null, noopTimer);
    defer timer.close();
    try timer.reserve();

    var mutex: wake_loop.Mutex = .{};
    defer mutex.deinit();

    var waiter: wake_loop.Waiter = .init;
    defer waiter.deinit();

    // Time-based warmup stabilizes CPU clocks (e.g. Apple Silicon DVFS ramp-up).
    const warmup_start = nowNs();
    var warmup_i: u64 = 0;
    while (true) : (warmup_i += 1) {
        _ = @call(.never_inline, benchNotify, .{&notifier});
        @call(.never_inline, benchDispatch, .{loop});
        _ = @call(.never_inline, benchTimerStartAt, .{ &timer, 1_000_000_000 + warmup_i });
        _ = @call(.never_inline, benchTimerCancel, .{&timer});
        if (warmup_i & 0x3ff == 0) {
            if (elapsedNs(warmup_start, nowNs())) |ns| {
                if (ns >= warmup_target_ns) break;
            } else if (warmup_i >= 20_000) break;
        }
    }

    // 1. Repeated notify while idle (coalesces to 1 wake).
    {
        var samples: [trial_count]u64 = undefined;
        var last_wake: u32 = 0;
        for (&samples) |*slot| {
            const b: u32 = @backingInt(loop.wakeGeneration());
            const t0 = nowNs();
            for (0..ops_count) |_| {
                std.mem.doNotOptimizeAway(@call(.never_inline, benchNotify, .{&notifier}));
            }
            const t1 = nowNs();
            const a: u32 = @backingInt(loop.wakeGeneration());
            last_wake = a -% b;
            slot.* = elapsedNs(t0, t1) orelse 0;
            @call(.never_inline, benchDispatch, .{loop});
        }
        printRow("notifier_coalesce_idle", ops_count, medianNs(&samples), last_wake);
    }

    // 2. notify + dispatch inside active enterDrive session (skips wake via TLS).
    {
        if (!loop.enterDrive()) return error.AlreadyRunning;
        defer loop.leaveDrive();
        var samples: [trial_count]u64 = undefined;
        var last_wake: u32 = 0;
        for (&samples) |*slot| {
            const b: u32 = @backingInt(loop.wakeGeneration());
            const t0 = nowNs();
            for (0..ops_count) |_| {
                std.mem.doNotOptimizeAway(@call(.never_inline, benchNotify, .{&notifier}));
                @call(.never_inline, benchDispatch, .{loop});
            }
            const t1 = nowNs();
            const a: u32 = @backingInt(loop.wakeGeneration());
            last_wake = a -% b;
            slot.* = elapsedNs(t0, t1) orelse 0;
        }
        printRow("notifier_drive_wake_skip", ops_count, medianNs(&samples), last_wake);
    }

    // 3. Contrast baseline: notify + dispatch + explicit wake() every turn.
    {
        var samples: [trial_count]u64 = undefined;
        var last_wake: u32 = 0;
        for (&samples) |*slot| {
            const b: u32 = @backingInt(loop.wakeGeneration());
            const t0 = nowNs();
            for (0..ops_count) |_| {
                std.mem.doNotOptimizeAway(@call(.never_inline, benchNotify, .{&notifier}));
                loop.wake();
                @call(.never_inline, benchDispatch, .{loop});
            }
            const t1 = nowNs();
            const a: u32 = @backingInt(loop.wakeGeneration());
            last_wake = a -% b;
            slot.* = elapsedNs(t0, t1) orelse 0;
        }
        printRow("notifier_dispatch_force_wake", ops_count, medianNs(&samples), last_wake);
    }

    // 4. Rescheduling a single reserved timer monotonically later (skips wake after root).
    {
        var samples: [trial_count]u64 = undefined;
        var last_wake: u32 = 0;
        for (&samples) |*slot| {
            const b: u32 = @backingInt(loop.wakeGeneration());
            const t0 = nowNs();
            for (0..ops_count) |i| {
                std.mem.doNotOptimizeAway(@call(.never_inline, benchTimerStartAt, .{ &timer, 1_000_000_000 + @as(u64, i) }));
            }
            const t1 = nowNs();
            const a: u32 = @backingInt(loop.wakeGeneration());
            last_wake = a -% b;
            slot.* = elapsedNs(t0, t1) orelse 0;
            _ = @call(.never_inline, benchTimerCancel, .{&timer});
        }
        printRow("timer_reschedule_reserved", ops_count, medianNs(&samples), last_wake);
    }

    // 5. Start + cancel a reserved timer inside active drive session (zero heap alloc, zero wake).
    {
        if (!loop.enterDrive()) return error.AlreadyRunning;
        defer loop.leaveDrive();
        var samples: [trial_count]u64 = undefined;
        var last_wake: u32 = 0;
        for (&samples) |*slot| {
            const b: u32 = @backingInt(loop.wakeGeneration());
            const t0 = nowNs();
            for (0..ops_count) |i| {
                std.mem.doNotOptimizeAway(@call(.never_inline, benchTimerStartAt, .{ &timer, 1_000_000_000 + @as(u64, i) }));
                std.mem.doNotOptimizeAway(@call(.never_inline, benchTimerCancel, .{&timer}));
            }
            const t1 = nowNs();
            const a: u32 = @backingInt(loop.wakeGeneration());
            last_wake = a -% b;
            slot.* = elapsedNs(t0, t1) orelse 0;
        }
        printRow("timer_start_cancel_drive", ops_count, medianNs(&samples), last_wake);
    }

    // 6. Uncontended native Mutex lock/unlock roundtrip.
    {
        var samples: [trial_count]u64 = undefined;
        var acc: u64 = 0;
        for (&samples) |*slot| {
            const t0 = nowNs();
            for (0..ops_count) |_| {
                @call(.never_inline, benchMutexRoundtrip, .{ &mutex, &acc });
            }
            const t1 = nowNs();
            slot.* = elapsedNs(t0, t1) orelse 0;
        }
        std.mem.doNotOptimizeAway(acc);
        printRow("mutex_uncontended_roundtrip", ops_count, medianNs(&samples), 0);
    }

    // 7. Waiter.generation() read (no waiters).
    {
        var samples: [trial_count]u64 = undefined;
        var acc: u32 = 0;
        for (&samples) |*slot| {
            const t0 = nowNs();
            for (0..ops_count) |_| {
                acc +%= @call(.never_inline, benchWaiterGeneration, .{&waiter});
            }
            const t1 = nowNs();
            slot.* = elapsedNs(t0, t1) orelse 0;
        }
        std.mem.doNotOptimizeAway(acc);
        printRow("waiter_generation", ops_count, medianNs(&samples), 0);
    }

    // 8. Waiter.signal() userspace fast path with no sleeping waiters.
    {
        var samples: [trial_count]u64 = undefined;
        var last_wake: u32 = 0;
        for (&samples) |*slot| {
            const b: u32 = @backingInt(waiter.generation());
            const t0 = nowNs();
            for (0..ops_count) |_| {
                @call(.never_inline, benchWaiterSignal, .{&waiter});
            }
            const t1 = nowNs();
            const a: u32 = @backingInt(waiter.generation());
            last_wake = a -% b;
            slot.* = elapsedNs(t0, t1) orelse 0;
        }
        printRow("waiter_signal_uncontended", ops_count, medianNs(&samples), last_wake);
    }
}
