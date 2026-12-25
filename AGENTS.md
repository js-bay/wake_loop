# Repository Rules

## Scope

`wake_loop` is a focused, zero-dependency Zig (`0.17.0+`) library providing a host-driven wake loop (`Loop`, `Notifier`, `Timer`) and low-level native OS synchronization (`wake_native`: `Mutex`, `Condition`, `Waiter`, `Generation`, `monotonicMs`, `sleepMs`).

- Not an `io_uring` / `epoll` / `kqueue` I/O multiplexer and must not depend on `std.Io.Threaded`.
- Supports only native multithreaded OS targets: Linux (including Android and OpenHarmony), Apple Darwin, and Windows. Reject `wasm32-wasi`, `freestanding`, and unsupported targets at compile time.
- Do not include compiler or standard-library patch scripts in this package.
- Keep `Generation` uniformly 32 bits wide and opaque (`enum(u32) { _ }`) on every supported target.
- Keep `wake_native` free of imports from `loop.zig` or `root.zig`.
- No `std.atomic.Value(u64)` in production code or tests so 32-bit targets compile cleanly.
- In `ReleaseFast`/`ReleaseSmall`, route fatal runtime invariants through a cold helper that uses `@trap()` (keeping `@panic(msg)` for `Debug`/`ReleaseSafe`) so `std.debug.defaultPanic` does not pull `std.Io.Threaded` into library builds.

## Documentation Sync

- `README.md` is generated from `docs/README.template.md`, `tools/docgen.zig` (which comptime-checks and renders public exports for `wake_loop`, `Loop`, `Notifier`, `Timer`, `Waiter`, and `Condition`), and `examples/*.zig`. Run `zig build docs` after API or example changes; never hand-edit `README.md`.

## Verification

Before committing:

- `zig build test-fmt`
- `zig build check-docs`
- `zig build test --summary all`
- `zig build test -Doptimize=ReleaseSafe --summary all`
- `zig build test -Doptimize=ReleaseFast --summary all`
- `zig build stress -Doptimize=ReleaseFast`
- `zig build bench`
- `zig build test -Dtsan=true --summary all` and `zig build stress -Dtsan=true` (on Linux)
- `zig build check-tests -Dtarget=<target>` for supported targets, plus `qemu-user` runs on static `-musl` 32-bit/big-endian targets in CI
