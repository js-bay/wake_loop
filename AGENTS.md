# Repository Rules

## Scope

`wake_loop` is a focused, zero-dependency Zig (`0.17.0+`) library providing a host-driven wake loop (`Loop`, `Notifier`, `Timer`) and low-level native OS synchronization (`wake_native`: `Mutex`, `Condition`, `Waiter`, `Generation`, `monotonicMs`, `sleepMs`).

- Not an `io_uring` / `epoll` / `kqueue` I/O multiplexer and must not depend on `std.Io.Threaded`.
- Supports only native multithreaded OS targets: Linux (including Android and OpenHarmony), Apple Darwin, and Windows. Reject `wasm32-wasi`, `freestanding`, and unsupported targets at compile time.
- Do not include compiler or standard-library patch scripts in this package.
- Keep `Generation` uniformly 32 bits wide and opaque (`enum(u32) { _ }`) on every supported target.
- Keep `wake_native` free of imports from `loop.zig` or `root.zig`.
- No `std.atomic.Value(u64)` in production code or tests so 32-bit targets compile cleanly.

## Documentation Sync

- `README.md` is generated from `docs/README.template.md`, `tools/docgen.zig` (which comptime-checks public exports against `src/root.zig` and `Loop`), and `examples/*.zig`. Run `zig build docs` after API or example changes; never hand-edit `README.md`.

## Verification

Before committing:

- `zig build test-fmt`
- `zig build check-docs`
- `zig build test --summary all`
- `zig build test -Doptimize=ReleaseSafe --summary all`
- `zig build check-tests -Dtarget=x86-linux-musl`
- `zig build check-tests -Dtarget=arm-linux-musleabihf`
- `zig build check-tests -Dtarget=x86-windows-gnu`
- `zig build check-tests -Dtarget=x86_64-windows-gnu`
- `zig build check-tests -Dtarget=s390x-linux-musl`
