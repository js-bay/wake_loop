const std = @import("std");
const wake_loop = @import("wake_loop");

pub fn main() !void {
    var mutex: wake_loop.Mutex = .{};
    defer mutex.deinit();
    var cond: wake_loop.Condition = .init;
    defer cond.deinit();

    var ready = false;
    var worker = try std.Thread.spawn(.{}, struct {
        fn run(m: *wake_loop.Mutex, c: *wake_loop.Condition, flag: *bool) void {
            m.lock();
            flag.* = true;
            c.signal();
            m.unlock();
        }
    }.run, .{ &mutex, &cond, &ready });
    defer worker.join();

    mutex.lock();
    defer mutex.unlock();
    while (!ready) cond.wait(&mutex);
}

test "example: sync_waiter" {
    var mutex: wake_loop.Mutex = .{};
    defer mutex.deinit();
    var cond: wake_loop.Condition = .init;
    defer cond.deinit();

    var ready = false;
    var worker = try std.Thread.spawn(.{}, struct {
        fn run(m: *wake_loop.Mutex, c: *wake_loop.Condition, flag: *bool) void {
            m.lock();
            flag.* = true;
            c.signal();
            m.unlock();
        }
    }.run, .{ &mutex, &cond, &ready });
    defer worker.join();

    mutex.lock();
    defer mutex.unlock();
    while (!ready) {
        try std.testing.expectEqual(wake_loop.Condition.WaitResult.notified, cond.waitTimeout(&mutex, 5_000));
    }
    try std.testing.expect(ready);
}
