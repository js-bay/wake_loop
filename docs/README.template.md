# {{PKG_NAME}}

A small, zero-dependency Zig (`{{MIN_ZIG}}+`) library for **host-driven wake loops, coalescing cross-thread notifications, one-shot timers, and native blocking synchronization**.

`wake_loop` is **not** an `io_uring`, `epoll`, or `kqueue` I/O multiplexer (for general async I/O, use `std.Io` or `libxev`). It calls OS blocking primitives directly without initializing `std.Io.Threaded`, making it well suited for embedded C ABI libraries, JS engines, UI frameworks, and mobile SDKs.

Version: `{{VERSION}}`

## Supported platforms

| Platform | `Mutex` | `Waiter` | Clock & sleep | Native dependency |
| --- | --- | --- | --- | --- |
| Linux, Android | `pthread_mutex_t` | `FUTEX_WAIT` / `FUTEX_WAKE` | Linux syscalls | `libc` + kernel |
| OpenHarmony | SDK `pthread_mutex_t` (`-Dohos-sysroot`) | `FUTEX_WAIT` / `FUTEX_WAKE` | Linux syscalls | SDK headers, `libc`, kernel |
| macOS, iOS | `pthread_mutex_t` | `pthread_cond_timedwait_relative_np` | `clock_gettime`, `nanosleep` | `libc` |
| Windows | `SRWLOCK` | `SRWLOCK` + `CONDITION_VARIABLE` | `GetTickCount64`, `Sleep` | `kernel32` |

Non-multithreaded targets such as `wasm32-wasi` and `freestanding` are rejected at compile time with a clear error message.

## Modules

This package exposes two modules from `build.zig`:

- `wake_loop` — full API (`Loop`, `Notifier`, `Timer`, and all `wake_native` primitives).
- `wake_native` — low-level `Mutex`, `Condition`, `Waiter`, `Generation`, `monotonicMs`, and `sleepMs` with no loop types.

## Top-level API

{{TOP_LEVEL_API}}

## `Loop` API

{{LOOP_API}}

## Examples

### One-shot timer (`examples/timer_basic.zig`)

{{EXAMPLE:examples/timer_basic.zig}}

### Cross-thread coalescing notification (`examples/cross_thread_notify.zig`)

{{EXAMPLE:examples/cross_thread_notify.zig}}

### Host-driven dispatch with virtual clock (`examples/host_drive.zig`)

{{EXAMPLE:examples/host_drive.zig}}

### Standalone `Mutex` and `Condition` (`examples/sync_waiter.zig`)

{{EXAMPLE:examples/sync_waiter.zig}}

## Ownership and lifetime rules

- Construct `Mutex`, `Waiter`, `Condition`, `Notifier`, and `Timer` at their final stable address; never copy after opening or first use.
- Call `Notifier.open` / `Timer.open` only on a closed handle (debug builds assert `state == .closed`).
- Stop and join all sending threads before calling `Notifier.close` or `Loop.destroy`.
- Call `Loop.destroy` only while the loop is idle and never from inside a callback.
- `Waiter.Generation` is a wrapping 32-bit opaque token on every platform; compare only for equality (`==` / `!=`).
- `Loop.requestStop()` affects `run()` only and always wakes waiters; `dispatch()` does not abort on `.stopped`, so external host drivers cannot stall on queued ready work.
- Under a custom clock (`setClock`), `run()` parks on external wakes rather than sleeping virtual delays as real wall time.
- Clock semantics differ across operating systems: Darwin `CLOCK_MONOTONIC` and Windows `GetTickCount64` (10–16 ms resolution) advance during system sleep; Linux `CLOCK_MONOTONIC` pauses during suspend.

## Benchmarks

See [docs/benchmarks.md](docs/benchmarks.md) for benchmark methodology and reproducible local runs.

## Build and verification commands

{{BUILD_STEPS}}
