# Benchmarks

These numbers measure `wake_loop` (`ReleaseFast`) on two machines—tracking before/after optimization rounds—and compare it against three mature event loop libraries: **`libxev`** (Zig), **`libuv` v1.53.0** (C), and **`libev` 4.33** (C, official release tarball).

The external comparison harness stays outside this repository so `wake_loop` remains zero-dependency. Every library compiles with the same toolchain (`zig 0.17.0` / bundled Clang `22.1.8`, `-OReleaseFast` / `-O3 -DNDEBUG`) and runs with `CLOCK_MONOTONIC`, an 80 ms time-based warmup, and the median of 5 trials (200,000 ops per workload; 10,000 round-trips for cross-thread ping-pong).

## Test machines

- **ARM64**: Apple M6 (12 cores), 16 GiB RAM, macOS 27.2.1 (Build 26B131, Darwin 27.2.0 `arm64`)
- **x86_64**: 11th Gen Intel Core i7-11700 @ 2.50GHz (8 cores / 16 threads), 31 GiB RAM, Arch Linux (`Linux 6.18.13-arch1-1 x86_64`)
- **Toolchain**: Zig `0.17.0` (C peers compiled with `zig cc`, Clang `22.1.8`)

## Built-in `zig build bench` (optimization progression)

Two rounds of disassembly-driven changes were applied:

- **Round 1**: Merged `Loop.dispatch()` from 4 `events_mutex` lock/unlock pairs to 1 pair (empty / single-callback turns); deferred `monotonicMs()` when `timer_heap` is empty; skipped `SYS_futex(FUTEX_WAKE)` on Linux when `FutexState.waiters == 0`; cached `&driving_loop` TLS across `dispatch()`; updated `Timer.startAt()` in place when already in the heap; released `events_mutex` before `wakeForEvent()` in `Notifier.notify()`; skipped `nowMs()` in `Loop.run()` when `deadline_ms == null` and the loop is `.idle` or `.ready`.
- **Round 2**: Replaced `@panic` with a cold `@trap()` helper in `ReleaseFast`/`ReleaseSmall` (eliminating `std.Io.Threaded` from library builds); moved `timer_heap` to a 4-ary SoA `MultiArrayList({ key: u128, timer: *Timer })` with branchless `u128` comparisons and hole-sifting (keeping full 64-bit `deadline_ms` + 64-bit `sequence` FIFO tie-breaking); removed unused `Timer.sequence`; outlined `ensureTimerCapacitySlow`; released `events_mutex` before `wakeForEvent()` in `Timer.startAt()`; switched Darwin `Mutex` to `os_unfair_lock` and Darwin `Waiter` to atomic `generation_value` + Dekker `waiters` counter; added a single-pending-notifier fast path in `Loop.dispatch(.{})`; guarded debug-only atomic assertions in `leaveDrive`/`destroy` with `std.debug.runtime_safety`.

| Workload (200K ops, `ns/op`, lower is faster) | ARM64 orig | ARM64 R1 | ARM64 R2 | x86_64 orig | x86_64 R1 | x86_64 R2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `notifier_coalesce_idle` (`wake_delta=1`) | 3.14 | 3.59 | **3.06** | 6.1 | 6.00 | **5.55** |
| `notifier_drive_wake_skip` (`wake_delta=0`) | 27.33 | 9.82 | **6.43** | 150.2 | 14.93 | **13.45** |
| `notifier_dispatch_force_wake` (`wake_delta=400000`) | 31.92 | 16.88 | **6.88** | — | 16.11 | **15.37** |
| `timer_reschedule_reserved` (`wake_delta=1`) | 4.64 | 4.00 | **3.00** | 7.1 | 6.63 | **6.41** |
| `timer_start_cancel_drive` (`wake_delta=0`) | 8.35 | 9.15 | **7.00** | — | 13.03 | 13.32 |
| `mutex_uncontended_roundtrip` | 3.21 | 3.37 | **2.64** | — | 4.91 | 4.91 |
| `waiter_generation` | 3.22 | 3.35 | **0.71** | — | 1.01 | **0.64** |
| `waiter_signal_uncontended` (`wake_delta=200000`) | 3.91 | 4.55 | **1.39** | — | 4.27 | 4.27 |

*(The earliest ARM64 run inlined small wrapper calls and used a 2,000-iteration warmup; R1/R2 use `@call(.never_inline, ...)` and an 80 ms time-based warmup.)*

## Cross-library comparison (`ns/op`, lower is faster)

### ARM64 (Apple M6, macOS 27.2.1)

| Workload | `wake_loop` (drive) | `wake_loop` (wake) | `libxev` (`kqueue`) | `libev` `4.33` | `libuv` `1.53.0` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `notifier_coalesce_idle` | 2.68 | — | 215.82 | **1.32** | 10.95 |
| `notifier_dispatch` | **6.51** | 6.99 | 565.10 | 274.55 | 376.88 |
| `timer_reschedule_single` | 3.05 | — | 15.49* | **2.24** | 3.13 |
| `timer_start_cancel` | 6.44 | — | 18.99* | **2.98** | 3.58 |
| `timer_heap_1k_random` | 12.14 | — | 15.68* | **8.42** | 45.95 |
| `timer_heap_1k_cyclic` (root → max) | **19.81** | — | 15.50* | 21.91 | 70.95 |
| `cross_thread_ping_pong` (10K rt) | **2,409.3** | — | 2,653.7 | 4,581.4 | 3,159.3 |

### x86_64 (Intel Core i7-11700, Arch Linux 6.18.13)

| Workload | `wake_loop` (drive) | `wake_loop` (wake) | `libxev` (`io_uring`) | `libev` `4.33` | `libuv` `1.53.0` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `notifier_coalesce_idle` | 5.98 | — | 110.02 | 10.72 | **4.48** |
| `notifier_dispatch` | **14.63** | 16.15 | 435.61 | 195.16 | 328.92 |
| `timer_reschedule_single` | 7.27 | — | 1.49* | **3.32** | 5.22 |
| `timer_start_cancel` | 14.78 | — | 3.92* | **4.43** | 6.98 |
| `timer_heap_1k_random` | 20.99 | — | 3.15* | **11.84** | 51.54 |
| `timer_heap_1k_cyclic` (root → max) | 36.02 | — | 2.64* | **29.87** | 101.07 |
| `cross_thread_ping_pong` (10K rt) | **3,469.8** | — | 4,072.4 | 4,099.3 | 3,893.2 |

## Handle sizes and stripped library size

| Library | Loop (ARM64 / x86_64) | Notifier / Async | Timer | Notes |
| --- | ---: | ---: | ---: | --- |
| `wake_loop` | 264 / 192 B | 56 B | 72 B | Darwin uses `os_unfair_lock` (4 B); Linux uses `pthread_mutex_t` + two `u32` atomics |
| `libxev` | 328 / 224 B | 4 B | 0 B | Requires external `Completion` (176 B on macOS `kqueue`, 128 B on Linux `io_uring`) |
| `libev` `4.33` | opaque | 40 B | 48 B | `struct ev_loop` is private to `ev.c` |
| `libuv` `1.53.0` | 1,072 / 848 B | 128 B | 152 B | Includes I/O, process, signal, and threadpool state |

Stripped object size of a minimal probe importing `wake_loop` and taking an external `std.mem.Allocator` (`-fstrip`):

| Target | `ReleaseFast` | `ReleaseSmall` | `Io.Threaded` / `defaultPanic` / `Dwarf` symbols |
| --- | ---: | ---: | ---: |
| `aarch64-macos` | 7,952 B | 8,560 B | 0 |
| `x86_64-linux-musl` | 9,072 B | 7,544 B | 0 |
| `arm-linux-musleabihf` | 8,368 B | 8,008 B | 0 |

*(Before replacing `@panic` with `@trap()` in `ReleaseFast`/`ReleaseSmall`, `aarch64-macos` pulled in 188,224 B / 176,120 B of `std.Io.Threaded`, DWARF, and 256 KiB/thread TLS.)*

## Fairness notes and why timer single-op results differ

- **Scope**: `wake_loop` is a host-driven loop over OS blocking waiters (`futex` on Linux/Android/OpenHarmony, atomic generation + `pthread_cond` on Darwin, `SRWLOCK`+`CONDITION_VARIABLE` on Windows). `libxev`, `libuv`, and `libev` are full I/O multiplexers (`io_uring`/`epoll`/`kqueue`).
- **Timer locking vs single-threaded timers**: Every `wake_loop` `Timer` call acquires `events_mutex` so timers remain thread-safe across threads (`os_unfair_lock` ~2.5 ns/pair on Apple M6; `pthread_mutex_t` ~4.9 ns/pair on i7-11700). `libev` and `libuv` timers are single-threaded with no mutex.
  - On `timer_reschedule_single`, `wake_loop`'s ARM64 cost (3.05 ns) is ~2.5 ns locking + ~0.55 ns timer logic—already beating single-threaded `libuv` (3.13 ns).
  - On `timer_start_cancel`, `wake_loop` locks twice (once in `startAt`, once in `cancel`), so ~5.0 ns (ARM64) or ~9.8 ns (x86_64) of the total is mutex overhead alone.
  - On `timer_heap_1k_random`, `wake_loop`'s 4-ary SoA heap (with full locking and 64-bit FIFO tie-breaking) beats `libuv` by **3.79×** on ARM64 and **2.46×** on x86_64; lock-free `libev 4.33` leads.
  - On `timer_heap_1k_cyclic` (worst-case root → max depth), `wake_loop` beats both `libev 4.33` (**19.81 vs 21.91 ns**) and `libuv` (**3.58× faster**) on ARM64 despite holding a mutex on every operation.
- **`notifier_dispatch`**: `libuv`, `libev`, and `libxev` cross the kernel (`eventfd`/`pipe`/`mach_msg` + `epoll_wait`/`kevent`/`io_uring`). `wake_loop` stays in user space when driving or when no thread is sleeping.
- **`notifier_coalesce_idle`**: `libev` checks an unlocked `sent` flag; `libxev` calls `mach_msg`/`eventfd` on every `notify()`. `wake_loop` locks `events_mutex` so `notify()` stays safe against handle teardown contracts.
- **\*`libxev` timer workloads**: `libxev.Timer.reset()` and `cancel()` record intent on the `Completion` and defer heap updates until the next `loop.run()`. Those rows measure submission overhead rather than immediate heap mutation.
- **`cross_thread_ping_pong`**: All four libraries block in their native OS wait path and wake from a second OS thread. This is the closest apples-to-apples wakeup latency measurement.

## Reproducing

```sh
zig build bench
```
