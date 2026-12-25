# Benchmarks

These numbers measure `wake_loop` (`ReleaseFast`) on two machines—before and after hot-path optimization—and compare it against three mature event loop libraries: **`libxev`** (Zig), **`libuv` v1.53.0** (C), and **`libev` v4.22** (C).

The external comparison harness stays outside this repository so `wake_loop` remains zero-dependency. Every library runs in its native optimized build (`-OReleaseFast` / `-O3 -DNDEBUG`) with the same `CLOCK_MONOTONIC` timer, an 80 ms time-based warmup, and the median of 5 trials (200,000 ops per workload; 10,000 round-trips for cross-thread ping-pong).

## Test machines

- **ARM64**: Apple M6 (12 cores), 16 GiB RAM, macOS 27.2.1 (Build 26B131, Darwin 27.2.0 `arm64`)
- **x86_64**: 11th Gen Intel Core i7-11700 @ 2.50GHz (8 cores / 16 threads), 31 GiB RAM, Arch Linux (`Linux 6.18.13-arch1-1 x86_64`)
- **Toolchain**: Zig `0.17.0` (`zig cc` / Clang for C libraries on Linux, Apple Clang `21.0.0` / Zig `0.17.0` on macOS)

## Built-in `zig build bench` (before vs after)

Key optimizations applied from disassembly inspection:

1. Merged `Loop.dispatch()` from 4 `events_mutex` lock/unlock pairs down to 1 pair for empty and single-callback turns (callbacks can only shrink the ready lists).
2. Deferred `monotonicMs()` in `Loop.dispatch()` until `timer_heap` is non-empty when `max_ms == null` and no custom clock is installed.
3. Skipped `SYS_futex(FUTEX_WAKE)` on Linux when `FutexState.waiters == 0` (Dekker `seq_cst` pairing with `waitFutex`).
4. Cached `&driving_loop` TLS pointer across `Loop.dispatch()` (avoiding the second Darwin TLV lookup) and skipped redundant stores when already driving.
5. Updated `Timer.startAt()` in place when already in the heap (single-direction sift, avoiding pop + re-append) and avoided `?u64` root-deadline spills.
6. Released `events_mutex` before `wakeForEvent()` in `Notifier.notify()`, and skipped `Loop.nowMs()` in `Loop.run()` when `deadline_ms == null` and the loop is `.idle` or `.ready`.

| Workload (200K ops, `ns/op`, lower is faster) | ARM64 before | ARM64 after | Speedup | x86_64 before | x86_64 after | Speedup |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `notifier_coalesce_idle` (`wake_delta=1`) | 3.14 | 3.59 | — | 6.1 | 6.00 | 1.02× |
| `notifier_drive_wake_skip` (`wake_delta=0`) | 27.33 | **9.82** | **2.78×** | 150.2 | **14.93** | **10.06×** |
| `notifier_dispatch_force_wake` (`wake_delta=400000`) | 31.92 | **16.88** | **1.89×** | — | **16.11** | — |
| `timer_reschedule_reserved` (`wake_delta=1`) | 4.64 | **4.00** | 1.16× | 7.1 | **6.63** | 1.07× |
| `timer_start_cancel_drive` (`wake_delta=0`) | 8.35 | 9.15 | — | — | 13.03 | — |
| `mutex_uncontended_roundtrip` | 3.21 | 3.37 | — | — | 4.91 | — |
| `waiter_generation` | 3.22 | 3.35 | — | — | 1.01 | — |
| `waiter_signal_uncontended` (`wake_delta=200000`) | 3.91 | 4.55 | — | — | 4.27 | — |

*(On ARM64, the earlier `bench.zig` inlined the small wrapper calls and used a 2,000-iteration warmup; the current `bench.zig` uses `@call(.never_inline, ...)` and an 80 ms warmup to avoid cold-clock artifacts and constant folding.)*

## Cross-library comparison (`ns/op`, lower is faster)

### ARM64 (Apple M6, macOS 27.2.1)

| Workload | `wake_loop` (drive) | `wake_loop` (wake) | `libxev` (`kqueue`) | `libev` `4.22` | `libuv` `1.53.0` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `notifier_coalesce_idle` | 4.01 | — | 265.94 | **1.38** | 13.18 |
| `notifier_dispatch` | **11.31** | 20.42 | 709.65 | 310.40 | 444.40 |
| `timer_reschedule_single` | 4.37 | — | 17.86* | **1.79** | 3.08 |
| `timer_start_cancel` | 9.37 | — | 22.30* | **2.80** | 3.62 |
| `timer_heap_1k_reschedule` | 16.70 | — | 19.62* | **8.81** | 39.72 |
| `cross_thread_ping_pong` (10K rt) | **2,458.0** | — | 4,533.9 | 4,174.3 | 3,439.3 |

### x86_64 (Intel Core i7-11700, Arch Linux 6.18.13)

| Workload | `wake_loop` (drive) | `wake_loop` (wake) | `libxev` (`io_uring`) | `libev` `4.22` | `libuv` `1.53.0` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `notifier_coalesce_idle` | 5.77 | — | 112.32 | 10.71 | **4.90** |
| `notifier_dispatch` | **15.91** | 17.59 | 436.26 | 194.33 | 336.57 |
| `timer_reschedule_single` | 7.48 | — | 1.61* | **3.25** | 5.29 |
| `timer_start_cancel` | 15.28 | — | 3.65* | **4.44** | 7.03 |
| `timer_heap_1k_reschedule` | 26.47 | — | 3.19* | **11.94** | 51.65 |
| `cross_thread_ping_pong` (10K rt) | **3,436.8** | — | 4,009.4 | 4,261.5 | 3,820.2 |

## Handle sizes (bytes)

| Library | Loop (ARM64 / x86_64) | Notifier / Async | Timer | Notes |
| --- | ---: | ---: | ---: | --- |
| `wake_loop` | 328 / 192 | 56 | 80 | Darwin waiter holds `pthread_mutex_t` + `pthread_cond_t`; Linux holds two `u32` atomics |
| `libxev` | 328 / 224 | 4 | 0 | Requires external `Completion` (176 B on macOS `kqueue`, 128 B on Linux `io_uring`) |
| `libev` `4.22` | opaque | 40 | 48 | `struct ev_loop` is private to `ev.c` |
| `libuv` `1.53.0` | 1,072 / 848 | 128 | 152 | Includes I/O, process, signal, and threadpool state |

## Fairness notes and architectural differences

- **Scope**: `wake_loop` is a host-driven loop over OS blocking waiters (`futex` on Linux/Android/OHOS, `pthread_cond` on Darwin, `SRWLOCK`+`CONDITION_VARIABLE` on Windows). `libxev`, `libuv`, and `libev` are full I/O multiplexers (`io_uring`/`epoll`/`kqueue`).
- **`notifier_dispatch`**: `libuv`, `libev`, and `libxev` always cross the kernel (`eventfd`/`pipe`/`mach_msg` + `epoll_wait`/`kevent`/`io_uring`). `wake_loop` stays in user space when driving or when no thread is sleeping in `futex`, which accounts for the 11×–63× gap.
- **`notifier_coalesce_idle`**: `libev` checks an unlocked flag (`w->sent`), and `libxev` calls `mach_msg`/`eventfd` on every `notify()`. `wake_loop` acquires `events_mutex` on every `notify()` so handle state stays thread-safe across `close()`/`notify()`.
- **Timer mutations (`libev`/`libuv` vs `wake_loop`)**: `libev` and `libuv` timers are single-threaded (no mutex). Every `wake_loop` `Timer` call acquires `events_mutex`. Even with locking, `wake_loop`'s contiguous binary heap beats `libuv`'s intrusive pointer heap on `timer_heap_1k_reschedule` by **2.38×** on ARM64 and **1.95×** on Linux x86_64; `libev`'s lock-free 4-ary heap leads both.
- **\*`libxev` timer workloads**: `libxev.Timer.reset()` and `cancel()` record intent on the `Completion` and defer heap updates until the next `loop.run()`. Those rows measure submission overhead rather than immediate heap mutation.
- **`cross_thread_ping_pong`**: All four libraries block in their native OS wait path and wake from a second OS thread (`wake_loop`: `Notifier.notify` ↔ `Loop.run`; `libxev`: `Async.notify` ↔ `loop.run(.until_done)`; `libev`: `ev_async_send` ↔ `ev_run`; `libuv`: `uv_async_send` ↔ `uv_run`). This is the closest apples-to-apples wakeup latency measurement.
- **`libev` version**: The standalone GitHub mirror used (`enki/libev`) is `4.22`, not the latest `4.33` tarball.

## Reproducing

```sh
zig build bench
```
