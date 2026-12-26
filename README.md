# wake_loop

A small, zero-dependency Zig (`0.17.0+`) library for **host-driven wake loops, coalescing cross-thread notifications, one-shot timers, and native blocking synchronization**.

`wake_loop` is **not** an `io_uring`, `epoll`, or `kqueue` I/O multiplexer (for general async I/O, use `std.Io` or `libxev`). It calls OS blocking primitives directly without initializing `std.Io.Threaded`, making it well suited for embedded C ABI libraries, JS engines, UI frameworks, and mobile SDKs.

Version: `0.1.0`

## Supported platforms

| Platform | `Mutex` | `Waiter` | Clock & sleep | Native dependency |
| --- | --- | --- | --- | --- |
| Linux, Android | `pthread_mutex_t` | `FUTEX_WAIT` / `FUTEX_WAKE` | Linux syscalls | `libc` + kernel |
| OpenHarmony | SDK `pthread_mutex_t` (`-Dohos-sysroot`) | `FUTEX_WAIT` / `FUTEX_WAKE` | Linux syscalls | SDK headers, `libc`, kernel |
| macOS, iOS | `os_unfair_lock` | atomic gen/waiters + `pthread_cond_timedwait_relative_np` | `clock_gettime`, `nanosleep` | `libc` |
| Windows | `SRWLOCK` | `SRWLOCK` + `CONDITION_VARIABLE` | `GetTickCount64`, `Sleep` | `kernel32` |

Non-multithreaded targets such as `wasm32-wasi` and `freestanding` are rejected at compile time with a clear error message.

## Modules

This package exposes two modules from `build.zig`:

- `wake_loop` — full API (`Loop`, `Notifier`, `Timer`, and all `wake_native` primitives).
- `wake_native` — low-level `Mutex`, `Condition`, `Waiter`, `Generation`, `monotonicMs`, and `sleepMs` with no loop types.

## Top-level API

| Name | Signature | Summary |
| --- | --- | --- |
| `Loop` | `struct` | Host-driven event loop owning timers, pending notifiers, clock, and waiter |
| `Notifier` | `struct` | Allocation-free cross-thread coalescing notification handle |
| `Timer` | `struct` | One-shot timer stored in the loop's shared min-heap |
| `Waiter` | `struct` | Generation-counted native wait primitive (futex / Darwin cond / Win32 SRW) |
| `Generation` | `enum(u32)` | Opaque wrapping equality-only generation token |
| `Mutex` | `type` | Native blocking mutex (os_unfair_lock / pthread / SRWLOCK / OpenHarmony SDK pthread) |
| `Condition` | `struct` | Condition variable built on `Waiter` and `Mutex` |
| `monotonicMs` | `fn () u64` | Monotonic millisecond timestamp matching the default `Loop.nowMs` |
| `sleepMs` | `fn (milliseconds: u64) void` | Sleeps the calling thread for at least `milliseconds` |


## `Loop` API

| Name | Signature | Summary |
| --- | --- | --- |
| `NextWake` | `union(enum)` | Result of `nextWake()`: `.ready`, `.at: u64`, or `.idle` |
| `DispatchOptions` | `struct` | Optional callback count (`max_callbacks`) and time (`max_ms`) budgets |
| `RunOptions` | `struct` | Optional `deadline_ms` and `dispatch` budgets for blocking `run()` |
| `RunError` | `error{AlreadyRunning, InvalidBudget}` | Errors returned by `Loop.run()` |
| `create` | `fn (allocator) error{OutOfMemory}!*Loop` | Allocates a new `Loop` instance |
| `destroy` | `fn (self: *Loop) void` | Detaches handles and frees the loop (must be idle, not inside a callback) |
| `setClock` | `fn (self: *Loop, ctx, now) void` | Installs or clears a custom monotonic clock |
| `nowMs` | `fn (self: *const Loop) u64` | Reads the active clock in milliseconds |
| `enterDrive` | `fn (self: *Loop) bool` | Marks this thread as driving the loop for an external wait loop |
| `leaveDrive` | `fn (self: *Loop) void` | Ends a drive session opened by `enterDrive` |
| `requestStop` | `fn (self: *Loop) void` | Thread-safe stop request for `run()`; always wakes waiters |
| `wake` | `fn (self: *Loop) void` | Signals the loop waiter |
| `wakeGeneration` | `fn (self: *Loop) Generation` | Snapshots the current waiter generation before checking predicates |
| `waitForWake` | `fn (self: *Loop, seen: Generation, timeout_ms: ?u64) bool` | Waits for a wake generation change or timeout |
| `dispatch` | `fn (self: *Loop, options: DispatchOptions) void` | Dispatches ready notifiers (before due timers) within budgets |
| `nextWake` | `fn (self: *Loop) NextWake` | Returns `.ready`, `.at`, or `.idle` |
| `run` | `fn (self: *Loop, options: RunOptions) RunError!void` | Blocks until `requestStop()` or `deadline_ms` |


## `Notifier` API

| Name | Signature | Summary |
| --- | --- | --- |
| `open` | `fn (self, loop, ctx, cb) void` | Registers a closed notifier on `loop` |
| `notify` | `fn (self) bool` | Thread-safe coalescing wake signal while alive |
| `close` | `fn (self) void` | Detaches after all senders have stopped |


## `Timer` API

| Name | Signature | Summary |
| --- | --- | --- |
| `Error` | `error{Closed, OutOfMemory}` | Errors returned by `reserve`, `startAt`, `startAfter` |
| `open` | `fn (self, loop, ctx, cb) void` | Registers a closed timer on `loop` |
| `reserve` | `fn (self) Error!void` | Reserves heap capacity until `close` |
| `startAt` | `fn (self, deadline_ms: u64) Error!void` | Schedules a one-shot callback at `deadline_ms` |
| `startAfter` | `fn (self, delay_ms: u64) Error!void` | Schedules a one-shot callback `delay_ms` from `nowMs()` |
| `cancel` | `fn (self) bool` | Removes a pending or ready schedule |
| `close` | `fn (self) void` | Cancels and detaches the timer |
| `isActive` | `fn (self) bool` | True while scheduled or ready |
| `deadlineMs` | `fn (self) ?u64` | Active deadline or `null` |


## `Waiter` API

| Name | Signature | Summary |
| --- | --- | --- |
| `init` | `Waiter` | Default-initialized waiter value |
| `deinit` | `fn (self) void` | Releases native waiter resources |
| `generation` | `fn (self) Generation` | Current wrapping 32-bit generation |
| `signal` | `fn (self) void` | Wakes at least one waiting thread |
| `broadcast` | `fn (self) void` | Wakes all waiting threads |
| `waitUntilChange` | `fn (self, expected: Generation, timeout_ms: ?u64) bool` | Waits for generation change or timeout |


## `Condition` API

| Name | Signature | Summary |
| --- | --- | --- |
| `WaitResult` | `enum { notified, timed_out }` | Return value of `waitTimeout` |
| `init` | `Condition` | Default-initialized condition value |
| `deinit` | `fn (self) void` | Releases native condition resources |
| `signal` | `fn (self) void` | Wakes at least one waiting thread |
| `broadcast` | `fn (self) void` | Wakes all waiting threads |
| `wait` | `fn (self, mutex: *Mutex) void` | Unlocks, waits, and relocks `mutex` |
| `waitTimeout` | `fn (self, mutex: *Mutex, timeout_ms: ?u64) WaitResult` | Timed wait that relocks `mutex` before returning |


## Examples

### One-shot timer (`examples/timer_basic.zig`)

```zig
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
```


### Cross-thread coalescing notification (`examples/cross_thread_notify.zig`)

```zig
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
```


### Host-driven dispatch with virtual clock (`examples/host_drive.zig`)

```zig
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
```


### Standalone `Mutex` and `Condition` (`examples/sync_waiter.zig`)

```zig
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
```


## Ownership and lifetime rules

- Construct `Mutex`, `Waiter`, `Condition`, `Notifier`, and `Timer` at their final stable address; never copy after opening or first use.
- Call `Notifier.open` / `Timer.open` only on a closed handle (debug builds assert `state == .closed`).
- Stop and join all threads calling `Notifier` or `Timer` methods before calling `close` or `Loop.destroy`.
- Call `Loop.destroy` only while the loop is idle and never from inside a callback.
- `Generation` is a wrapping 32-bit opaque token on every platform; compare only for equality (`==` / `!=`).
- `Loop.requestStop()` affects `run()` only and always wakes waiters; `dispatch()` does not abort on `.stopped`, so external host drivers cannot stall on queued ready work.
- Under a custom clock (`setClock`), `run()` parks on external wakes rather than sleeping virtual delays as real wall time.
- Clock semantics differ across operating systems: Darwin `CLOCK_MONOTONIC` and Windows `GetTickCount64` (10–16 ms resolution) advance during system sleep; Linux `CLOCK_MONOTONIC` pauses during suspend.

## Benchmarks

Measured in `ReleaseFast` on Apple M6 (macOS 27.2.1 `arm64`) and Intel Core i7-11700 (Arch Linux `6.18.13 x86_64`), Zig `0.17.0`, median of 5 trials.

| Workload (`ns/op`, lower is faster) | `wake_loop` (ARM64 / x86_64) | `libxev` | `libev` `4.33` | `libuv` `1.53.0` |
| --- | ---: | ---: | ---: | ---: |
| `notifier_coalesce_idle` (200K) | 2.68 / 5.98 | 215.82 / 110.02 | **1.32** / 10.72 | 10.95 / **4.48** |
| `notifier_dispatch` (200K, drive) | **6.51** / **14.63** | 565.10 / 435.61 | 274.55 / 195.16 | 376.88 / 328.92 |
| `timer_reschedule_single` (200K) | 3.05 / 7.27 | 15.49* / 1.49* | **2.24** / **3.32** | 3.13 / 5.22 |
| `timer_heap_1k_random` (200K) | 12.14 / 20.99 | 15.68* / 3.15* | **8.42** / **11.84** | 45.95 / 51.54 |
| `timer_heap_1k_cyclic` (200K) | **19.81** / 36.02 | 15.50* / 2.64* | 21.91 / **29.87** | 70.95 / 101.07 |
| `cross_thread_ping_pong` (10K rt) | **2,409** / **3,470** | 2,654 / 4,072 | 4,581 / 4,099 | 3,159 / 3,893 |

`wake_loop` acquires `events_mutex` on every `Notifier`/`Timer` call (`os_unfair_lock` ~2.5 ns on Apple M6, `pthread_mutex_t` ~4.9 ns on i7-11700); `libev` and `libuv` timers are single-threaded. \*`libxev` defers timer heap mutations until `loop.run()`. Stripped `ReleaseFast` probe size is `7.9–9.1 KB` with zero `std.Io.Threaded` symbols. See [docs/benchmarks.md](docs/benchmarks.md) for full methodology, round-by-round progression, handle sizes, and fairness caveats.

## Build and verification commands

| Command | Purpose |
| --- | --- |
| `zig build test-fmt` | Check formatting of Zig sources, examples, tools, and manifests |
| `zig build check-docs` | Verify README.md matches template, examples, and API reflection |
| `zig build docs` | Regenerate README.md from docs/README.template.md, src/root.zig, and examples/*.zig |
| `zig build test --summary all` | Run unit, contract, example, and host docgen tests |
| `zig build test -Doptimize=ReleaseSafe --summary all` | Run test suite under ReleaseSafe |
| `zig build test -Dtsan=true --summary all` | Run test suite under ThreadSanitizer |
| `zig build fuzz --summary all` | Run randomized state-machine fuzz tests |
| `zig build bench` | Run wake_loop microbenchmark |
| `zig build stress -Doptimize=ReleaseFast` | Build and run native synchronization stress executable |
| `zig build build-tests -Dtarget=<target>` | Build test and fuzz executables without running them |
| `zig build check-tests -Dtarget=<target>` | Compile tests, fuzz, bench, stress, and examples for a supported target |

