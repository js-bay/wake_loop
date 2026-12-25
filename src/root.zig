//! Host-driven wake loop with coalescing cross-thread notifiers, one-shot timers, and native synchronization primitives.
//!
//! `wake_loop` is NOT an `io_uring` / `epoll` / `kqueue` I/O multiplexer. It calls OS blocking primitives directly without initializing `std.Io`.

const sync = @import("wake_native");
const loop_mod = @import("loop.zig");

pub const Loop = loop_mod.Loop;
pub const Notifier = loop_mod.Notifier;
pub const Timer = loop_mod.Timer;
pub const Waiter = sync.Waiter;
pub const Generation = sync.Generation;
pub const Mutex = sync.Mutex;
pub const Condition = sync.Condition;
pub const monotonicMs = sync.monotonicMs;
pub const sleepMs = sync.sleepMs;
