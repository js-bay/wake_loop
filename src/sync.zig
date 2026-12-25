//! Low-level native synchronization, waiting, monotonic clock, and sleep primitives.
//!
//! Exposed both directly as the `wake_native` module (no loop types) and re-exported from `wake_loop`.

const native = @import("native.zig");

pub const Generation = native.Generation;
pub const Mutex = native.Mutex;
pub const monotonicMs = native.monotonicMs;
pub const sleepMs = native.sleepMs;

/// Generation-counted waiter that prevents lost wakes between checking a predicate and sleeping.
pub const Waiter = struct {
    state: native.State = native.init,

    pub const init: Waiter = .{};

    pub fn deinit(self: *Waiter) void {
        native.destroy(&self.state);
    }

    pub fn generation(self: *Waiter) Generation {
        return native.generation(&self.state);
    }

    pub fn signal(self: *Waiter) void {
        native.signal(&self.state);
    }

    pub fn broadcast(self: *Waiter) void {
        native.broadcast(&self.state);
    }

    /// Waits until the generation differs from `expected` or `timeout_ms` elapses.
    ///
    /// Returns `true` if the generation changed, `false` on timeout. Passing `null` waits indefinitely. Always recheck the caller's predicate after waking.
    pub fn waitUntilChange(self: *Waiter, expected: Generation, timeout_ms: ?u64) bool {
        return native.waitUntilChange(&self.state, expected, timeout_ms);
    }
};

/// Condition variable built on `Waiter` and `Mutex`.
///
/// Construct at a stable address with `.init`. Call `signal` or `broadcast` while holding the associated mutex or while otherwise guaranteeing the `Condition` outlives the wake call.
pub const Condition = struct {
    pub const WaitResult = enum { notified, timed_out };

    native: Waiter = .init,

    pub const init: Condition = .{};

    pub fn deinit(self: *Condition) void {
        self.native.deinit();
    }

    pub fn signal(self: *Condition) void {
        self.native.signal();
    }

    pub fn broadcast(self: *Condition) void {
        self.native.broadcast();
    }

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        _ = self.waitTimeout(mutex, null);
    }

    /// Captures the waiter generation before releasing `mutex` so no signal can be missed. Relocks `mutex` before returning.
    pub fn waitTimeout(self: *Condition, mutex: *Mutex, timeout_ms: ?u64) WaitResult {
        const gen = self.native.generation();
        mutex.unlock();
        defer mutex.lock();
        return if (self.native.waitUntilChange(gen, timeout_ms)) .notified else .timed_out;
    }
};
