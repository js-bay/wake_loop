const std = @import("std");
const wake_loop = @import("wake_loop");

const Clock = struct {
    now_ms: u64 = 100,

    fn read(ctx: ?*anyopaque) u64 {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        return self.now_ms;
    }
};

const Counter = struct {
    fires: usize = 0,

    fn onTimer(ctx: ?*anyopaque, _: *wake_loop.Timer) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.fires += 1;
    }
};

pub fn main() !void {
    const loop = try wake_loop.Loop.create(std.heap.page_allocator);
    defer loop.destroy();

    var clock: Clock = .{};
    loop.setClock(&clock, Clock.read);

    var counter: Counter = .{};
    var timer: wake_loop.Timer = .{};
    timer.open(loop, &counter, Counter.onTimer);
    defer timer.close();

    try timer.startAfter(50);
    clock.now_ms = 150;
    loop.dispatch(.{ .max_callbacks = 1 });
}

test "example: host_drive" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    var clock: Clock = .{};
    loop.setClock(&clock, Clock.read);

    var counter: Counter = .{};
    var timer: wake_loop.Timer = .{};
    timer.open(loop, &counter, Counter.onTimer);
    defer timer.close();

    try timer.startAfter(50);
    try std.testing.expectEqual(wake_loop.Loop.NextWake{ .at = 150 }, loop.nextWake());

    clock.now_ms = 149;
    loop.dispatch(.{});
    try std.testing.expectEqual(@as(usize, 0), counter.fires);

    clock.now_ms = 150;
    loop.dispatch(.{ .max_callbacks = 1 });
    try std.testing.expectEqual(@as(usize, 1), counter.fires);
    try std.testing.expectEqual(wake_loop.Loop.NextWake.idle, loop.nextWake());
}
