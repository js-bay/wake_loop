//! Native synchronization and waiter stress executable.

const std = @import("std");
const wake_loop = @import("wake_loop");

const producer_count = 4;
const signals_per_producer = 250_000;
const total_signals = producer_count * signals_per_producer;
const zero_timeout_waits = 100_000;
const lifecycle_count = 20_000;

pub fn main() !void {
    // 1. Native mutex serialization stress.
    {
        const Shared = struct {
            mutex: wake_loop.Mutex = .{},
            count: usize = 0,
            failed: std.atomic.Value(bool) = .init(false),
        };
        var shared: Shared = .{};
        defer shared.mutex.deinit();

        var threads: [producer_count]std.Thread = undefined;
        var spawned: usize = 0;
        defer for (threads[0..spawned]) |t| t.join();
        for (&threads) |*slot| {
            slot.* = try std.Thread.spawn(.{}, struct {
                fn run(s: *Shared) void {
                    for (0..50_000) |_| {
                        s.mutex.lock();
                        if (s.mutex.tryLock()) s.failed.store(true, .release);
                        s.count += 1;
                        s.mutex.unlock();
                    }
                }
            }.run, .{&shared});
            spawned += 1;
        }
        for (threads[0..spawned]) |t| t.join();
        spawned = 0;
        if (shared.failed.load(.acquire) or shared.count != producer_count * 50_000) return error.MutexStressFailed;
    }

    // 2. Multi-producer signal storm on Waiter.
    {
        var waiter: wake_loop.Waiter = .init;
        defer waiter.deinit();
        const start_gen: u32 = @backingInt(waiter.generation());
        var threads: [producer_count]std.Thread = undefined;
        var spawned: usize = 0;
        defer for (threads[0..spawned]) |t| t.join();
        for (&threads) |*slot| {
            slot.* = try std.Thread.spawn(.{}, struct {
                fn run(w: *wake_loop.Waiter) void {
                    for (0..signals_per_producer) |_| w.signal();
                }
            }.run, .{&waiter});
            spawned += 1;
        }
        for (threads[0..spawned]) |t| t.join();
        spawned = 0;
        const end_gen: u32 = @backingInt(waiter.generation());
        if (end_gen -% start_gen != total_signals) return error.SignalCountMismatch;
    }

    // 3. Zero-timeout wait responsiveness.
    {
        var waiter: wake_loop.Waiter = .init;
        defer waiter.deinit();
        const gen = waiter.generation();
        for (0..zero_timeout_waits) |_| {
            if (waiter.waitUntilChange(gen, 0)) return error.UnexpectedWake;
        }
    }

    // 4. Loop + handle lifecycle churn.
    for (0..lifecycle_count) |_| {
        const loop = try wake_loop.Loop.create(std.heap.page_allocator);
        defer loop.destroy();
        var notifier: wake_loop.Notifier = .{};
        notifier.open(loop, null, struct {
            fn cb(_: ?*anyopaque, _: *wake_loop.Notifier) void {}
        }.cb);
        defer notifier.close();
        _ = notifier.notify();
        loop.dispatch(.{});
    }

    std.debug.print("result=PASS signals={d} zero_waits={d} lifecycles={d}\n", .{
        total_signals,
        zero_timeout_waits,
        lifecycle_count,
    });
}
