# {{PKG_NAME}}

A small, zero-dependency Zig (`{{MIN_ZIG}}+`) library for **host-driven wake loops, coalescing cross-thread notifications, one-shot timers, and native blocking synchronization**.

`wake_loop` is **not** an `io_uring`, `epoll`, or `kqueue` I/O multiplexer (for general async I/O, use `std.Io` or `libxev`). It calls OS blocking primitives directly without initializing `std.Io.Threaded`, making it well suited for embedded C ABI libraries, JS engines, UI frameworks, and mobile SDKs.

Version: `{{VERSION}}`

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

{{TOP_LEVEL_API}}

## `Loop` API

{{LOOP_API}}

## `Notifier` API

{{NOTIFIER_API}}

## `Timer` API

{{TIMER_API}}

## `Waiter` API

{{WAITER_API}}

## `Condition` API

{{CONDITION_API}}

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

{{BUILD_STEPS}}
