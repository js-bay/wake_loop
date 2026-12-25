# Benchmarks

Run the standalone release benchmark with:

```sh
zig build bench
```

`src/bench.zig` measures three core paths under `ReleaseFast`:

- `notifier_coalesce_idle` — repeated `Notifier.notify()` calls while idle (verifies pending notifications coalesce into a single waiter wake).
- `notifier_drive_wake_skip` — owner-thread `notify()` + `dispatch()` inside an active `enterDrive()` session (verifies redundant waiter wakes are skipped via the thread-local driving pointer).
- `timer_reschedule_reserved` — rescheduling a pre-reserved `Timer` with zero heap allocations.

Record machine CPU, OS, Zig version, and raw `zig build bench` output whenever publishing updated numbers.
