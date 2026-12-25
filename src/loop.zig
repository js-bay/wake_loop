//! Host-driven wake loop with coalescing cross-thread notifiers and one-shot timers.

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("wake_native");

const Waiter = sync.Waiter;
const Generation = sync.Generation;
const Mutex = sync.Mutex;

// Android API < 29 uses emulated TLS (`__emutls_get_address`), which can allocate on a thread's first access.
// Disable the TLS wake-skip optimization on Android so `Notifier.notify()` remains allocation-free from external C threads.
const use_tls_wake_skip = builtin.abi != .android;
threadlocal var driving_loop: ?*Loop = null;

pub const Notifier = struct {
    const State = enum { idle, pending, ready, closed };

    loop: ?*Loop = null,
    ctx: ?*anyopaque = null,
    callback: ?*const fn (?*anyopaque, *Notifier) void = null,
    state: State = .closed,
    again: bool = false,
    registered_next: ?*Notifier = null,
    registered_prev: ?*Notifier = null,
    queue_next: ?*Notifier = null,

    /// Registers a notifier on `loop`. Call only on a closed handle kept at a stable address until `close` or `Loop.destroy`.
    pub fn open(self: *Notifier, loop: *Loop, ctx: ?*anyopaque, callback: *const fn (?*anyopaque, *Notifier) void) void {
        std.debug.assert(self.state == .closed and self.loop == null);
        self.* = .{ .loop = loop, .ctx = ctx, .callback = callback, .state = .idle };
        loop.registerNotifier(self);
    }

    /// Thread-safe and allocation-free while the handle and `loop` remain alive (do not call concurrently with `close` or `Loop.destroy`). Multiple notifies before a dispatch coalesce into one callback.
    pub fn notify(self: *Notifier) bool {
        const loop = self.loop orelse return false;
        var should_wake = false;
        {
            loop.events_mutex.lock();
            defer loop.events_mutex.unlock();
            switch (self.state) {
                .closed => return false,
                .idle => {
                    loop.appendNotifierPendingLocked(self);
                    should_wake = true;
                },
                .pending => {},
                .ready => {
                    if (!self.again) {
                        self.again = true;
                        should_wake = true;
                    }
                },
            }
        }
        if (should_wake) loop.wakeForEvent();
        return true;
    }

    /// Detaches the notifier from its loop. Stop and join all sending threads before calling `close`.
    pub fn close(self: *Notifier) void {
        const loop = self.loop orelse return;
        loop.events_mutex.lock();
        defer loop.events_mutex.unlock();
        if (self.state == .closed) return;
        loop.removeNotifierQueueLocked(self);
        loop.removeNotifierRegisteredLocked(self);
        self.state = .closed;
        self.again = false;
        self.loop = null;
    }
};

pub const Timer = struct {
    const State = enum { idle, heap, ready, closed };

    pub const Error = error{ Closed, OutOfMemory };

    loop: ?*Loop = null,
    ctx: ?*anyopaque = null,
    callback: ?*const fn (?*anyopaque, *Timer) void = null,
    state: State = .closed,
    deadline_ms: u64 = 0,
    sequence: u64 = 0,
    heap_index: usize = 0,
    reserved: bool = false,
    registered_next: ?*Timer = null,
    registered_prev: ?*Timer = null,
    ready_next: ?*Timer = null,

    /// Registers a timer on `loop`. Call only on a closed handle kept at a stable address until `close` or `Loop.destroy`.
    pub fn open(self: *Timer, loop: *Loop, ctx: ?*anyopaque, callback: *const fn (?*anyopaque, *Timer) void) void {
        std.debug.assert(self.state == .closed and self.loop == null);
        self.* = .{ .loop = loop, .ctx = ctx, .callback = callback, .state = .idle };
        loop.registerTimer(self);
    }

    /// Reserves heap capacity until `close` so future `startAt` / `startAfter` calls cannot fail with `OutOfMemory`.
    pub fn reserve(self: *Timer) Error!void {
        const loop = self.loop orelse return error.Closed;
        loop.events_mutex.lock();
        defer loop.events_mutex.unlock();
        if (self.state == .closed) return error.Closed;
        if (self.reserved) return;
        const needed = loop.timer_heap.items.len + loop.unscheduled_reserved_count + (if (self.state == .heap) @as(usize, 0) else @as(usize, 1));
        try loop.ensureTimerCapacityLocked(needed);
        self.reserved = true;
        if (self.state != .heap) loop.unscheduled_reserved_count += 1;
    }

    /// Schedules a one-shot callback at `deadline_ms` in the `Loop.nowMs()` time domain. On failure, any previous schedule stays intact.
    pub fn startAt(self: *Timer, deadline_ms: u64) Error!void {
        const loop = self.loop orelse return error.Closed;
        loop.events_mutex.lock();
        defer loop.events_mutex.unlock();
        if (self.state == .closed) return error.Closed;
        const was_in_heap = (self.state == .heap);
        if (!self.reserved and !was_in_heap) {
            try loop.ensureTimerCapacityLocked(loop.timer_heap.items.len + loop.unscheduled_reserved_count + 1);
        }
        const has_root = loop.timer_heap.items.len != 0;
        const prev_root_deadline = if (has_root) loop.timer_heap.items[0].deadline_ms else 0;
        const should_wake = !has_root or deadline_ms < prev_root_deadline;
        if (was_in_heap) {
            const old_deadline = self.deadline_ms;
            self.deadline_ms = deadline_ms;
            self.sequence = loop.next_timer_sequence;
            loop.next_timer_sequence +%= 1;
            const idx = self.heap_index;
            if (deadline_ms < old_deadline) {
                if (idx != 0) loop.siftTimerUpLocked(idx);
            } else if (loop.timer_heap.items.len > 1) {
                loop.siftTimerDownLocked(idx);
                if (deadline_ms == old_deadline and idx != 0 and self.heap_index == idx) {
                    loop.siftTimerUpLocked(idx);
                }
            }
            if (should_wake) loop.wakeForEvent();
            return;
        }
        if (self.state == .ready) loop.removeTimerReadyLocked(self);
        self.deadline_ms = deadline_ms;
        self.sequence = loop.next_timer_sequence;
        loop.next_timer_sequence +%= 1;
        if (self.reserved) {
            std.debug.assert(loop.unscheduled_reserved_count != 0);
            loop.unscheduled_reserved_count -= 1;
        }
        self.state = .heap;
        self.heap_index = loop.timer_heap.items.len;
        loop.timer_heap.appendAssumeCapacity(self);
        loop.siftTimerUpLocked(self.heap_index);
        if (should_wake) loop.wakeForEvent();
    }

    /// Schedules a one-shot callback `delay_ms` after `loop.nowMs()`.
    pub fn startAfter(self: *Timer, delay_ms: u64) Error!void {
        const loop = self.loop orelse return error.Closed;
        const now = loop.nowMs();
        return self.startAt(std.math.add(u64, now, delay_ms) catch std.math.maxInt(u64));
    }

    /// Cancels a pending or ready timer. Returns `true` if a scheduled firing was removed.
    pub fn cancel(self: *Timer) bool {
        const loop = self.loop orelse return false;
        loop.events_mutex.lock();
        defer loop.events_mutex.unlock();
        if (self.state != .heap and self.state != .ready) return false;
        loop.removeTimerScheduleLocked(self);
        return true;
    }

    /// Cancels and detaches the timer from its loop.
    pub fn close(self: *Timer) void {
        const loop = self.loop orelse return;
        loop.events_mutex.lock();
        defer loop.events_mutex.unlock();
        if (self.state == .closed) return;
        loop.removeTimerScheduleLocked(self);
        loop.removeTimerRegisteredLocked(self);
        if (self.reserved) {
            self.reserved = false;
            std.debug.assert(loop.unscheduled_reserved_count != 0);
            loop.unscheduled_reserved_count -= 1;
        }
        self.state = .closed;
        self.loop = null;
    }

    pub fn isActive(self: *Timer) bool {
        const loop = self.loop orelse return false;
        loop.events_mutex.lock();
        defer loop.events_mutex.unlock();
        return self.state == .heap or self.state == .ready;
    }

    /// Returns the active deadline when scheduled or ready, otherwise `null`.
    pub fn deadlineMs(self: *Timer) ?u64 {
        const loop = self.loop orelse return null;
        loop.events_mutex.lock();
        defer loop.events_mutex.unlock();
        if (self.state == .heap or self.state == .ready) return self.deadline_ms;
        return null;
    }
};

pub const Loop = struct {
    const RunState = enum(u8) { idle, running, stopped };

    pub const NextWake = union(enum) {
        /// Pending or ready work is already queued; run another turn immediately.
        ready,
        /// Earliest scheduled timer deadline in the `Loop.nowMs()` time domain.
        at: u64,
        /// No work is queued or scheduled.
        idle,
    };

    pub const DispatchOptions = struct {
        /// Maximum number of notifier + timer callbacks to invoke in one turn. `null` drains the full ready snapshot. Notifiers run before timers; exhaustion leaves remaining work queued and `nextWake()` returns `.ready`.
        max_callbacks: ?usize = null,
        /// Maximum elapsed time in `Loop.nowMs()` units for one turn. `null` imposes no time limit.
        max_ms: ?u64 = null,
    };

    pub const RunOptions = struct {
        /// Optional absolute deadline in `Loop.nowMs()` units after which `run()` exits.
        deadline_ms: ?u64 = null,
        dispatch: DispatchOptions = .{},
    };

    allocator: std.mem.Allocator,
    waiter: Waiter = .init,
    run_state: std.atomic.Value(RunState) = .init(.idle),
    events_mutex: Mutex = .{},
    notifier_registered: ?*Notifier = null,
    notifier_pending_head: ?*Notifier = null,
    notifier_pending_tail: ?*Notifier = null,
    notifier_ready_head: ?*Notifier = null,
    notifier_ready_tail: ?*Notifier = null,
    timer_registered: ?*Timer = null,
    timer_heap: std.ArrayList(*Timer) = .empty,
    timer_ready_head: ?*Timer = null,
    timer_ready_tail: ?*Timer = null,
    next_timer_sequence: u64 = 0,
    unscheduled_reserved_count: usize = 0,
    dispatching_events: bool = false,
    clock_ctx: ?*anyopaque = null,
    clock_fn: ?*const fn (?*anyopaque) u64 = null,

    pub fn create(allocator: std.mem.Allocator) error{OutOfMemory}!*Loop {
        const loop = try allocator.create(Loop);
        loop.* = .{ .allocator = allocator };
        return loop;
    }

    /// Detaches all remaining handles without invoking callbacks and frees the loop. Finish all driving, waiting, waking, and notifying threads before calling `destroy`; do not call from a callback.
    pub fn destroy(self: *Loop) void {
        if (comptime use_tls_wake_skip) std.debug.assert(driving_loop != self);
        std.debug.assert(self.run_state.load(.acquire) == .idle);
        self.events_mutex.lock();
        std.debug.assert(!self.dispatching_events);
        var notifier = self.notifier_registered;
        while (notifier) |handle| {
            notifier = handle.registered_next;
            handle.state = .closed;
            handle.loop = null;
            handle.again = false;
            handle.registered_next = null;
            handle.registered_prev = null;
            handle.queue_next = null;
        }
        var timer = self.timer_registered;
        while (timer) |handle| {
            timer = handle.registered_next;
            handle.state = .closed;
            handle.loop = null;
            handle.registered_next = null;
            handle.registered_prev = null;
            handle.ready_next = null;
            handle.reserved = false;
        }
        self.notifier_registered = null;
        self.notifier_pending_head = null;
        self.notifier_pending_tail = null;
        self.notifier_ready_head = null;
        self.notifier_ready_tail = null;
        self.timer_registered = null;
        self.unscheduled_reserved_count = 0;
        self.timer_ready_head = null;
        self.timer_ready_tail = null;
        self.timer_heap.deinit(self.allocator);
        self.events_mutex.unlock();
        self.events_mutex.deinit();
        self.waiter.deinit();
        self.allocator.destroy(self);
    }

    /// Replaces the clock used for `nowMs`, timer due checks, `Timer.startAfter`, time budgets, and `run`. Pass `null` to restore `monotonicMs`. Call only while no other thread accesses `nowMs`.
    pub fn setClock(self: *Loop, ctx: ?*anyopaque, now: ?*const fn (?*anyopaque) u64) void {
        self.clock_ctx = ctx;
        self.clock_fn = now;
    }

    pub fn nowMs(self: *const Loop) u64 {
        if (self.clock_fn) |clock| return clock(self.clock_ctx);
        return sync.monotonicMs();
    }

    fn wakeForEvent(self: *Loop) void {
        // Only skip waking when the calling thread itself is actively inside a drive/dispatch session for this exact loop.
        if (comptime use_tls_wake_skip) {
            if (driving_loop == self) return;
        }
        self.wake();
    }

    /// Marks the calling thread as driving this loop for an external wait loop (paired with `leaveDrive`). Returns `false` if another drive session or `dispatch()` is already active.
    /// While active on targets with native TLS, same-thread `Notifier.notify()` and `Timer.startAt()` skip signaling the waiter; external drivers must check `nextWake()` before calling `waitForWake()`.
    pub fn enterDrive(self: *Loop) bool {
        if (comptime use_tls_wake_skip) {
            if (driving_loop == self) return false;
        }
        if (self.run_state.cmpxchgStrong(.idle, .running, .seq_cst, .seq_cst) != null) return false;
        if (comptime use_tls_wake_skip) driving_loop = self;
        return true;
    }

    /// Ends the drive session opened by `enterDrive`. Must be called on the same thread that entered the session.
    pub fn leaveDrive(self: *Loop) void {
        std.debug.assert(self.run_state.load(.acquire) != .idle);
        if (comptime use_tls_wake_skip) {
            std.debug.assert(driving_loop == self);
            driving_loop = null;
        }
        self.run_state.store(.idle, .seq_cst);
    }

    /// Requests that the active `run()` exit. Safe from any thread; always wakes waiting callers. Does not abort `dispatch()` so external host drivers cannot stall on leftover ready queues.
    pub fn requestStop(self: *Loop) void {
        _ = self.run_state.cmpxchgStrong(.running, .stopped, .seq_cst, .seq_cst);
        self.wake();
    }

    fn isStopRequested(self: *const Loop) bool {
        return self.run_state.load(.seq_cst) == .stopped;
    }

    pub fn wake(self: *Loop) void {
        self.waiter.signal();
    }

    pub fn wakeGeneration(self: *Loop) Generation {
        return self.waiter.generation();
    }

    pub fn waitForWake(self: *Loop, seen: Generation, timeout_ms: ?u64) bool {
        return self.waiter.waitUntilChange(seen, timeout_ms);
    }

    /// Dispatches ready notifiers (before due timers) according to `options`. Call from a single driver thread only; reentrant calls return immediately so newly triggered work waits for a later turn.
    pub fn dispatch(self: *Loop, options: DispatchOptions) void {
        if (self.dispatching_events) return;
        const tls_slot = if (comptime use_tls_wake_skip) &driving_loop else {};
        const prev_driving = if (comptime use_tls_wake_skip) tls_slot.* else null;
        if (comptime use_tls_wake_skip) {
            if (prev_driving != self) tls_slot.* = self;
        }
        defer if (comptime use_tls_wake_skip) {
            if (prev_driving != self) tls_slot.* = prev_driving;
        };

        self.dispatching_events = true;
        defer self.dispatching_events = false;

        const need_eager_clock = options.max_ms != null or self.clock_fn != null;
        var turn_started: u64 = if (need_eager_clock) self.nowMs() else 0;
        var remaining = options.max_callbacks;

        self.events_mutex.lock();
        self.snapshotNotifiersLocked();
        if (self.timer_heap.items.len != 0) {
            if (!need_eager_clock) turn_started = sync.monotonicMs();
            self.snapshotTimersLocked(turn_started);
        }

        const allow_first = (if (remaining) |left| left != 0 else true) and (if (options.max_ms) |limit| limit != 0 else true);
        if (!allow_first) {
            self.events_mutex.unlock();
            return;
        }

        var had_more = false;
        if (self.popNextNotifierLocked()) |item| {
            had_more = self.notifier_ready_head != null or self.timer_ready_head != null;
            self.events_mutex.unlock();
            consumeBudget(&remaining);
            item.callback(item.ctx, item.handle);
        } else if (self.popNextTimerLocked()) |item| {
            had_more = self.timer_ready_head != null;
            self.events_mutex.unlock();
            consumeBudget(&remaining);
            item.callback(item.ctx, item.handle);
        } else {
            self.events_mutex.unlock();
            return;
        }

        while (had_more) {
            if (!self.budgetAllows(&remaining, options.max_ms, turn_started)) return;
            self.events_mutex.lock();
            if (self.popNextNotifierLocked()) |item| {
                had_more = self.notifier_ready_head != null or self.timer_ready_head != null;
                self.events_mutex.unlock();
                consumeBudget(&remaining);
                item.callback(item.ctx, item.handle);
            } else if (self.popNextTimerLocked()) |item| {
                had_more = self.timer_ready_head != null;
                self.events_mutex.unlock();
                consumeBudget(&remaining);
                item.callback(item.ctx, item.handle);
            } else {
                self.events_mutex.unlock();
                return;
            }
        }
    }

    /// Reports whether work is immediately ready, scheduled at a future timestamp, or idle.
    pub fn nextWake(self: *Loop) NextWake {
        self.events_mutex.lock();
        defer self.events_mutex.unlock();
        if (self.notifier_pending_head != null or self.notifier_ready_head != null or self.timer_ready_head != null) {
            return .ready;
        }
        if (self.timer_heap.items.len == 0) return .idle;
        return .{ .at = self.timer_heap.items[0].deadline_ms };
    }

    /// Drives the loop until `requestStop()` is called or `options.deadline_ms` is reached. Under a custom clock, future deadlines park only for external wakes rather than sleeping virtual delays as wall time.
    pub const RunError = error{ AlreadyRunning, InvalidBudget };

    pub fn run(self: *Loop, options: RunOptions) RunError!void {
        if (options.dispatch.max_callbacks == 0 or options.dispatch.max_ms == 0) return error.InvalidBudget;
        if (self.dispatching_events) return error.AlreadyRunning;
        if (!self.enterDrive()) return error.AlreadyRunning;
        defer self.leaveDrive();
        while (!self.isStopRequested()) {
            const seen = self.wakeGeneration();
            self.dispatch(options.dispatch);
            if (self.isStopRequested()) break;
            const next = self.nextWake();
            if (next == .ready) {
                if (options.deadline_ms) |limit| {
                    if (self.nowMs() >= limit) break;
                }
                continue;
            }
            const timeout: ?u64 = blk: {
                if (options.deadline_ms == null and next == .idle) break :blk null;
                const now = self.nowMs();
                if (options.deadline_ms) |limit| {
                    if (now >= limit) return;
                }
                var t: ?u64 = switch (next) {
                    .ready => unreachable,
                    .at => |deadline| if (deadline <= now) 0 else deadline - now,
                    .idle => null,
                };
                if (options.deadline_ms) |limit| {
                    const remaining = if (limit <= now) 0 else limit - now;
                    t = if (t) |current| @min(current, remaining) else remaining;
                }
                break :blk t;
            };
            if (timeout) |delay| if (delay == 0) continue;
            if (self.clock_fn != null) {
                _ = self.waitForWake(seen, null);
                continue;
            }
            _ = self.waitForWake(seen, timeout);
        }
    }

    fn consumeBudget(remaining: *?usize) void {
        if (remaining.*) |*left| left.* -|= 1;
    }

    fn budgetAllows(self: *const Loop, remaining: *?usize, max_ms: ?u64, turn_started: u64) bool {
        if (remaining.*) |left| if (left == 0) return false;
        if (max_ms) |limit| if (self.nowMs() -| turn_started >= limit) return false;
        return true;
    }

    fn registerNotifier(self: *Loop, handle: *Notifier) void {
        self.events_mutex.lock();
        defer self.events_mutex.unlock();
        handle.registered_next = self.notifier_registered;
        handle.registered_prev = null;
        if (self.notifier_registered) |old_head| old_head.registered_prev = handle;
        self.notifier_registered = handle;
    }

    fn appendNotifierPendingLocked(self: *Loop, handle: *Notifier) void {
        handle.state = .pending;
        handle.queue_next = null;
        if (self.notifier_pending_tail) |tail| tail.queue_next = handle else self.notifier_pending_head = handle;
        self.notifier_pending_tail = handle;
    }

    fn removeNotifierQueueLocked(self: *Loop, handle: *Notifier) void {
        self.removeNotifierFromQueueLocked(&self.notifier_pending_head, &self.notifier_pending_tail, handle);
        self.removeNotifierFromQueueLocked(&self.notifier_ready_head, &self.notifier_ready_tail, handle);
        handle.queue_next = null;
    }

    fn removeNotifierFromQueueLocked(_: *Loop, head: *?*Notifier, tail: *?*Notifier, target: *Notifier) void {
        var previous: ?*Notifier = null;
        var current = head.*;
        while (current) |handle| : (current = handle.queue_next) {
            if (handle != target) {
                previous = handle;
                continue;
            }
            const next = handle.queue_next;
            if (previous) |prior| prior.queue_next = next else head.* = next;
            if (tail.* == handle) tail.* = previous;
            return;
        }
    }

    fn removeNotifierRegisteredLocked(self: *Loop, target: *Notifier) void {
        if (target.registered_prev) |previous| previous.registered_next = target.registered_next else self.notifier_registered = target.registered_next;
        if (target.registered_next) |next| next.registered_prev = target.registered_prev;
        target.registered_next = null;
        target.registered_prev = null;
    }

    fn registerTimer(self: *Loop, handle: *Timer) void {
        self.events_mutex.lock();
        defer self.events_mutex.unlock();
        handle.registered_next = self.timer_registered;
        handle.registered_prev = null;
        if (self.timer_registered) |old_head| old_head.registered_prev = handle;
        self.timer_registered = handle;
    }

    fn removeTimerRegisteredLocked(self: *Loop, target: *Timer) void {
        if (target.registered_prev) |previous| previous.registered_next = target.registered_next else self.timer_registered = target.registered_next;
        if (target.registered_next) |next| next.registered_prev = target.registered_prev;
        target.registered_next = null;
        target.registered_prev = null;
    }

    fn timerBefore(left: *Timer, right: *Timer) bool {
        return left.deadline_ms < right.deadline_ms or (left.deadline_ms == right.deadline_ms and left.sequence < right.sequence);
    }

    fn siftTimerUpLocked(self: *Loop, start: usize) void {
        var index = start;
        while (index != 0) {
            const parent = (index - 1) / 2;
            if (!timerBefore(self.timer_heap.items[index], self.timer_heap.items[parent])) break;
            self.swapTimersLocked(index, parent);
            index = parent;
        }
    }

    fn siftTimerDownLocked(self: *Loop, start: usize) void {
        var index = start;
        while (true) {
            const left = index * 2 + 1;
            if (left >= self.timer_heap.items.len) return;
            const right = left + 1;
            const child = if (right < self.timer_heap.items.len and timerBefore(self.timer_heap.items[right], self.timer_heap.items[left])) right else left;
            if (!timerBefore(self.timer_heap.items[child], self.timer_heap.items[index])) return;
            self.swapTimersLocked(index, child);
            index = child;
        }
    }

    fn ensureTimerCapacityLocked(self: *Loop, wanted_len: usize) error{OutOfMemory}!void {
        if (self.timer_heap.capacity >= wanted_len) return;
        var capacity = @max(@as(usize, 8), self.timer_heap.capacity);
        while (capacity < wanted_len) capacity *= 2;
        try self.timer_heap.ensureTotalCapacityPrecise(self.allocator, capacity);
    }

    fn swapTimersLocked(self: *Loop, left: usize, right: usize) void {
        const a = self.timer_heap.items[left];
        const b = self.timer_heap.items[right];
        self.timer_heap.items[left] = b;
        self.timer_heap.items[right] = a;
        a.heap_index = right;
        b.heap_index = left;
    }

    fn removeTimerHeapLocked(self: *Loop, handle: *Timer) void {
        const index = handle.heap_index;
        const last = self.timer_heap.pop().?;
        if (index < self.timer_heap.items.len) {
            self.timer_heap.items[index] = last;
            last.heap_index = index;
            self.siftTimerDownLocked(index);
            self.siftTimerUpLocked(last.heap_index);
        }
        handle.state = .idle;
        if (handle.reserved) self.unscheduled_reserved_count += 1;
    }

    fn removeTimerReadyLocked(self: *Loop, target: *Timer) void {
        var previous: ?*Timer = null;
        var current = self.timer_ready_head;
        while (current) |handle| : (current = handle.ready_next) {
            if (handle != target) {
                previous = handle;
                continue;
            }
            const next = handle.ready_next;
            if (previous) |prior| prior.ready_next = next else self.timer_ready_head = next;
            if (self.timer_ready_tail == handle) self.timer_ready_tail = previous;
            handle.ready_next = null;
            handle.state = .idle;
            return;
        }
    }

    fn removeTimerScheduleLocked(self: *Loop, handle: *Timer) void {
        switch (handle.state) {
            .heap => self.removeTimerHeapLocked(handle),
            .ready => self.removeTimerReadyLocked(handle),
            else => {},
        }
    }

    fn snapshotNotifiersLocked(self: *Loop) void {
        if (self.notifier_pending_head) |head| {
            if (self.notifier_ready_tail) |tail| tail.queue_next = head else self.notifier_ready_head = head;
            self.notifier_ready_tail = self.notifier_pending_tail;
            self.notifier_pending_head = null;
            self.notifier_pending_tail = null;
            var current: ?*Notifier = head;
            while (current) |handle| : (current = handle.queue_next) handle.state = .ready;
        }
    }

    fn snapshotTimersLocked(self: *Loop, now_ms: u64) void {
        while (self.timer_heap.items.len != 0 and self.timer_heap.items[0].deadline_ms <= now_ms) {
            const timer = self.timer_heap.items[0];
            self.removeTimerHeapLocked(timer);
            timer.state = .ready;
            timer.ready_next = null;
            if (self.timer_ready_tail) |tail| tail.ready_next = timer else self.timer_ready_head = timer;
            self.timer_ready_tail = timer;
        }
    }

    const PoppedNotifier = struct {
        handle: *Notifier,
        callback: *const fn (?*anyopaque, *Notifier) void,
        ctx: ?*anyopaque,
    };

    const PoppedTimer = struct {
        handle: *Timer,
        callback: *const fn (?*anyopaque, *Timer) void,
        ctx: ?*anyopaque,
    };

    fn popNextNotifierLocked(self: *Loop) ?PoppedNotifier {
        const handle = self.notifier_ready_head orelse return null;
        self.notifier_ready_head = handle.queue_next;
        if (self.notifier_ready_head == null) self.notifier_ready_tail = null;
        handle.queue_next = null;
        if (handle.again) {
            handle.again = false;
            self.appendNotifierPendingLocked(handle);
        } else {
            handle.state = .idle;
        }
        return .{
            .handle = handle,
            .callback = handle.callback.?,
            .ctx = handle.ctx,
        };
    }

    fn popNextTimerLocked(self: *Loop) ?PoppedTimer {
        const handle = self.timer_ready_head orelse return null;
        self.timer_ready_head = handle.ready_next;
        if (self.timer_ready_head == null) self.timer_ready_tail = null;
        handle.ready_next = null;
        handle.state = .idle;
        return .{
            .handle = handle,
            .callback = handle.callback.?,
            .ctx = handle.ctx,
        };
    }
};
