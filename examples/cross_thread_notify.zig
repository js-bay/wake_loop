const std = @import("std");
const wake_loop = @import("wake_loop");

const State = struct {
    loop: *wake_loop.Loop,
    calls: usize = 0,

    fn onNotify(ctx: ?*anyopaque, _: *wake_loop.Notifier) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.loop.requestStop();
    }
};

pub fn main() !void {
    const loop = try wake_loop.Loop.create(std.heap.page_allocator);
    defer loop.destroy();

    var state: State = .{ .loop = loop };
    var notifier: wake_loop.Notifier = .{};
    notifier.open(loop, &state, State.onNotify);
    defer notifier.close();

    var worker = try std.Thread.spawn(.{}, struct {
        fn run(n: *wake_loop.Notifier) void {
            _ = n.notify();
            _ = n.notify();
        }
    }.run, .{&notifier});
    defer worker.join();

    try loop.run(.{ .deadline_ms = loop.nowMs() + 5_000 });
}

test "example: cross_thread_notify" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    var state: State = .{ .loop = loop };
    var notifier: wake_loop.Notifier = .{};
    notifier.open(loop, &state, State.onNotify);
    defer notifier.close();

    var worker = try std.Thread.spawn(.{}, struct {
        fn run(n: *wake_loop.Notifier) void {
            _ = n.notify();
            _ = n.notify();
        }
    }.run, .{&notifier});
    defer worker.join();

    try loop.run(.{ .deadline_ms = loop.nowMs() + 5_000 });
    try std.testing.expect(state.calls >= 1);
}
