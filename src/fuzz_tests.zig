//! Randomized single-threaded state-machine fuzz tests for `wake_loop.Loop`, `Timer`, and `Notifier`.

const std = @import("std");
const wake_loop = @import("wake_loop");

const max_timers = 8;
const max_notifiers = 4;

const CallbackAction = enum(u8) {
    none,
    self_rearm_same,
    self_rearm_later,
    self_close,
    cancel_next,
    notify_zero,
};

const TimerSlot = struct {
    raw: wake_loop.Timer = .{},
    open: bool = false,
    reserved: bool = false,
    armed_deadline: ?u64 = null,
    cb_action: CallbackAction = .none,
    fires: usize = 0,
};

const NotifierSlot = struct {
    raw: wake_loop.Notifier = .{},
    open: bool = false,
    pending: bool = false,
    re_notify: bool = false,
    fires: usize = 0,
};

const Harness = struct {
    loop: *wake_loop.Loop,
    now_ms: u64 = 1_000,
    timers: [max_timers]TimerSlot = @splat(.{}),
    notifiers: [max_notifiers]NotifierSlot = @splat(.{}),

    fn readClock(ctx: ?*anyopaque) u64 {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        return self.now_ms;
    }

    fn onTimer(ctx: ?*anyopaque, timer: *wake_loop.Timer) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        const idx = self.findTimer(timer) orelse unreachable;
        const slot = &self.timers[idx];
        slot.fires += 1;
        slot.armed_deadline = null;
        switch (slot.cb_action) {
            .none => {},
            .self_rearm_same => {
                if (slot.open and (slot.raw.startAt(self.now_ms) catch null) != null) {
                    slot.armed_deadline = self.now_ms;
                }
            },
            .self_rearm_later => {
                const dl = self.now_ms + 5;
                if (slot.open and (slot.raw.startAt(dl) catch null) != null) {
                    slot.armed_deadline = dl;
                }
            },
            .self_close => {
                slot.raw.close();
                slot.open = false;
                slot.reserved = false;
            },
            .cancel_next => {
                const next = &self.timers[(idx + 1) % max_timers];
                if (next.open) {
                    _ = next.raw.cancel();
                    next.armed_deadline = null;
                }
            },
            .notify_zero => {
                if (self.notifiers[0].open and self.notifiers[0].raw.notify()) {
                    self.notifiers[0].pending = true;
                }
            },
        }
    }

    fn onNotify(ctx: ?*anyopaque, notifier: *wake_loop.Notifier) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        const idx = self.findNotifier(notifier) orelse unreachable;
        const slot = &self.notifiers[idx];
        slot.fires += 1;
        slot.pending = false;
        if (slot.re_notify) {
            slot.re_notify = false;
            if (slot.raw.notify()) slot.pending = true;
        }
    }

    fn findTimer(self: *Harness, ptr: *wake_loop.Timer) ?usize {
        for (&self.timers, 0..) |*slot, i| if (&slot.raw == ptr) return i;
        return null;
    }

    fn findNotifier(self: *Harness, ptr: *wake_loop.Notifier) ?usize {
        for (&self.notifiers, 0..) |*slot, i| if (&slot.raw == ptr) return i;
        return null;
    }

    fn checkInvariants(self: *Harness) !void {
        var expected_unscheduled_reserved: usize = 0;
        var expected_pending_notifier = false;
        var expected_earliest: ?u64 = null;

        for (&self.timers) |*t| {
            try std.testing.expectEqual(t.armed_deadline != null, t.raw.isActive());
            try std.testing.expectEqual(t.armed_deadline, t.raw.deadlineMs());
            if (t.reserved and t.raw.state != .heap) expected_unscheduled_reserved += 1;
            if (t.armed_deadline) |dl| {
                if (expected_earliest == null or dl < expected_earliest.?) expected_earliest = dl;
            }
        }
        for (&self.notifiers) |*n| {
            // A notifier that was re-notified while `.ready` (again == true) stays `.pending` after dequeue.
            if (n.raw.state == .pending or n.raw.state == .ready) expected_pending_notifier = true;
            if (n.pending and n.open) try std.testing.expect(n.raw.state == .pending or n.raw.state == .ready or n.raw.again);
        }
        try std.testing.expectEqual(expected_unscheduled_reserved, self.loop.unscheduled_reserved_count);

        const next = self.loop.nextWake();
        if (expected_pending_notifier or (expected_earliest != null and self.hasReadyTimer())) {
            try std.testing.expectEqual(wake_loop.Loop.NextWake.ready, next);
        } else if (expected_earliest) |dl| {
            try std.testing.expectEqual(wake_loop.Loop.NextWake{ .at = dl }, next);
        } else {
            try std.testing.expectEqual(wake_loop.Loop.NextWake.idle, next);
        }
    }

    fn hasReadyTimer(self: *Harness) bool {
        for (&self.timers) |*t| {
            if (t.raw.state == .ready) return true;
        }
        return false;
    }
};

test "fuzz: randomized Loop, Timer, and Notifier state transitions preserve invariants" {
    const loop = try wake_loop.Loop.create(std.testing.allocator);
    defer loop.destroy();

    var h: Harness = .{ .loop = loop };
    loop.setClock(&h, Harness.readClock);
    defer {
        for (&h.timers) |*t| if (t.open) t.raw.close();
        for (&h.notifiers) |*n| if (n.open) n.raw.close();
    }

    var prng = std.Random.DefaultPrng.init(0x5A3E_0192_CAFE_7711);
    const rng = prng.random();

    for (0..6000) |_| {
        const op = rng.uintLessThan(u8, 12);
        switch (op) {
            0, 1 => {
                const i = rng.uintLessThan(usize, max_timers);
                var t = &h.timers[i];
                if (!t.open) {
                    t.raw.open(loop, &h, Harness.onTimer);
                    t.open = true;
                    t.reserved = false;
                    t.armed_deadline = null;
                }
                t.cb_action = @fromBackingInt(@intCast(rng.uintLessThan(u8, 6)));
                const dl = h.now_ms + rng.uintLessThan(u64, 15);
                try t.raw.startAt(dl);
                t.armed_deadline = dl;
            },
            2 => {
                const i = rng.uintLessThan(usize, max_timers);
                var t = &h.timers[i];
                if (t.open) {
                    try t.raw.reserve();
                    t.reserved = true;
                }
            },
            3 => {
                const i = rng.uintLessThan(usize, max_timers);
                var t = &h.timers[i];
                if (t.open) {
                    _ = t.raw.cancel();
                    t.armed_deadline = null;
                }
            },
            4 => {
                const i = rng.uintLessThan(usize, max_timers);
                var t = &h.timers[i];
                if (t.open) {
                    t.raw.close();
                    t.open = false;
                    t.reserved = false;
                    t.armed_deadline = null;
                }
            },
            5, 6 => {
                const i = rng.uintLessThan(usize, max_notifiers);
                var n = &h.notifiers[i];
                if (!n.open) {
                    n.raw.open(loop, &h, Harness.onNotify);
                    n.open = true;
                    n.pending = false;
                }
                n.re_notify = rng.boolean();
                if (n.raw.notify()) n.pending = true;
            },
            7 => {
                const i = rng.uintLessThan(usize, max_notifiers);
                var n = &h.notifiers[i];
                if (n.open) {
                    n.raw.close();
                    n.open = false;
                    n.pending = false;
                    n.re_notify = false;
                }
            },
            8 => {
                h.now_ms += rng.uintLessThan(u64, 10);
            },
            9, 10 => {
                const budget: ?usize = if (rng.boolean()) rng.uintLessThan(usize, 5) else null;
                loop.dispatch(.{ .max_callbacks = budget });
            },
            else => {
                loop.dispatch(.{});
            },
        }
        try h.checkInvariants();
    }
}
