const std = @import("std");
const wake_loop = @import("wake_loop");

const State = struct {
    loop: *wake_loop.Loop,
    fired: bool = false,

    fn onTimer(ctx: ?*anyopaque, _: *wake_loop.Timer) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.fired = true;
        self.loop.requestStop();
    }
};

pub fn main() !void {
    const loop = try wake_loop.Loop.create(std.heap.page_allocator);
    defer loop.destroy();

    var state: State = .{ .loop = loop };
    var timer: wake_loop.Timer = .{};
    timer.open(loop, &state, State.onTimer);
    defer timer.close();

    try timer.startAfter(10);
    try loop.run(.{ .deadline_ms = loop.nowMs() + 5_000 });
}

test "example: timer_basic" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    var state: State = .{ .loop = loop };
    var timer: wake_loop.Timer = .{};
    timer.open(loop, &state, State.onTimer);
    defer timer.close();

    try timer.startAfter(5);
    try loop.run(.{ .deadline_ms = loop.nowMs() + 5_000 });
    try std.testing.expect(state.fired);
}
