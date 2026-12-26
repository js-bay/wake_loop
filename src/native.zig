//! Native blocking synchronization, waiting, monotonic clock, and sleep primitives.
//!
//! Calls operating-system APIs directly without initializing or depending on `std.Io`.

const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;
const is_darwin = builtin.os.tag.isDarwin();
const is_linux = builtin.os.tag == .linux;
const is_ohos = builtin.abi == .ohos or builtin.abi == .ohoseabi;

comptime {
    if (!is_windows and !is_darwin and !is_linux) {
        @compileError("wake_loop supports only native multithreaded targets: Linux (including Android and OpenHarmony), Apple Darwin, and Windows");
    }
}

// Keep @panic messages in Debug/ReleaseSafe, but trap directly in ReleaseFast/ReleaseSmall so defaultPanic does not pull std.Io.Threaded into library builds.
inline fn coldFail(comptime message: []const u8) noreturn {
    @branchHint(.cold);
    if (builtin.mode == .debug or builtin.mode == .safe) {
        @panic(message);
    }
    @trap();
}

/// Opaque equality-only generation token returned by `Waiter.generation`.
///
/// The counter wraps at 32 bits on every supported platform so behavior stays uniform across 32-bit and 64-bit targets. Only compare generations for equality (`==` / `!=`).
pub const Generation = enum(u32) { _ };

/// Blocking native mutex for shared state.
///
/// Construct with `.{}` at its final address, then call `lock`, `unlock`, or `tryLock`. Do not copy after first use or lock recursively. Call `deinit` only after all threads have finished using it.
pub const Mutex = if (is_windows) WindowsMutex else if (is_darwin) DarwinMutex else PthreadMutex;

const pthread_api = if (is_ohos) @import("ohos_pthread") else std.c;

const WindowsMutex = struct {
    inner: std.os.windows.SRWLOCK = std.os.windows.SRWLOCK_INIT,

    pub fn lock(self: *WindowsMutex) void {
        AcquireSRWLockExclusive(&self.inner);
    }

    pub fn unlock(self: *WindowsMutex) void {
        ReleaseSRWLockExclusive(&self.inner);
    }

    pub fn tryLock(self: *WindowsMutex) bool {
        return @backingInt(TryAcquireSRWLockExclusive(&self.inner)) != 0;
    }

    pub fn deinit(_: *WindowsMutex) void {}
};

// Public Apple API (macOS 10.12+ / iOS 10.0+); 4 bytes, no destroy syscall, faster than pthread_mutex_t on uncontended hot paths.
const DarwinMutex = struct {
    inner: OsUnfairLock = .{},

    pub fn lock(self: *DarwinMutex) void {
        os_unfair_lock_lock(&self.inner);
    }

    pub fn unlock(self: *DarwinMutex) void {
        os_unfair_lock_unlock(&self.inner);
    }

    pub fn tryLock(self: *DarwinMutex) bool {
        return os_unfair_lock_trylock(&self.inner);
    }

    pub fn deinit(_: *DarwinMutex) void {}
};

const PthreadMutex = struct {
    inner: pthread_api.pthread_mutex_t = if (is_ohos) pthread_api.wake_loop_mutex_initializer else std.c.PTHREAD_MUTEX_INITIALIZER,

    pub fn lock(self: *PthreadMutex) void {
        checkPthreadResult(pthread_api.pthread_mutex_lock(&self.inner), "mutex lock failed");
    }

    pub fn unlock(self: *PthreadMutex) void {
        checkPthreadResult(pthread_api.pthread_mutex_unlock(&self.inner), "mutex unlock failed");
    }

    pub fn tryLock(self: *PthreadMutex) bool {
        const result = pthreadResultCode(pthread_api.pthread_mutex_trylock(&self.inner));
        if (result == 0) return true;
        if (result == pthread_busy) return false;
        coldFail("mutex tryLock failed");
    }

    pub fn deinit(self: *PthreadMutex) void {
        checkPthreadResult(pthread_api.pthread_mutex_destroy(&self.inner), "mutex destroyed while in use");
    }
};

fn pthreadResultCode(result: anytype) c_int {
    return if (@TypeOf(result) == c_int) result else @intCast(@backingInt(result));
}

const pthread_busy: c_int = if (is_ohos) pthread_api.EBUSY else @intCast(@backingInt(std.posix.E.BUSY));

fn checkPthreadResult(result: anytype, comptime message: []const u8) void {
    if (pthreadResultCode(result) != 0) coldFail(message);
}

const WindowsState = struct {
    mutex: std.os.windows.SRWLOCK = std.os.windows.SRWLOCK_INIT,
    condition: std.os.windows.CONDITION_VARIABLE = std.os.windows.CONDITION_VARIABLE_INIT,
    generation_value: u32 = 0,
};

// Atomic generation + Dekker waiter count skips pthread_mutex/pthread_cond_broadcast when no thread is sleeping.
const DarwinState = struct {
    mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    condition: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    generation_value: std.atomic.Value(u32) = .init(0),
    waiters: std.atomic.Value(u32) = .init(0),
};

// Linux, Android, and OpenHarmony wait directly on the 32-bit futex word so timeouts remain monotonic and 32-bit targets need no 64-bit atomics.
const FutexState = struct {
    generation_value: std.atomic.Value(u32) = .init(0),
    waiters: std.atomic.Value(u32) = .init(0),
};

pub const State = if (is_windows) WindowsState else if (is_linux) FutexState else DarwinState;
pub const init: State = .{};

pub fn destroy(state: *State) void {
    if (comptime is_darwin) {
        const cond_result = std.c.pthread_cond_destroy(&state.condition);
        const mutex_result = std.c.pthread_mutex_destroy(&state.mutex);
        if (@backingInt(cond_result) != 0 or @backingInt(mutex_result) != 0) {
            coldFail("waiter destroyed while in use");
        }
    }
}

pub fn generation(state: *State) Generation {
    if (comptime is_windows) {
        AcquireSRWLockExclusive(&state.mutex);
        defer ReleaseSRWLockExclusive(&state.mutex);
        return @fromBackingInt(@intCast(state.generation_value));
    }
    return @fromBackingInt(@intCast(state.generation_value.load(.acquire)));
}

pub fn signal(state: *State) void {
    wake(state, false);
}

pub fn broadcast(state: *State) void {
    wake(state, true);
}

fn wake(state: *State, all: bool) void {
    if (comptime is_windows) {
        AcquireSRWLockExclusive(&state.mutex);
        state.generation_value +%= 1;
        if (all) WakeAllConditionVariable(&state.condition) else WakeConditionVariable(&state.condition);
        ReleaseSRWLockExclusive(&state.mutex);
    } else if (comptime is_linux) {
        _ = state.generation_value.fetchAdd(1, .seq_cst);
        if (state.waiters.load(.seq_cst) != 0) {
            // Wake all waiters so a newer-generation waiter cannot consume the only wake and strand an older-generation waiter.
            futexWake(&state.generation_value, @intCast(std.math.maxInt(i32)));
        }
    } else {
        _ = state.generation_value.fetchAdd(1, .seq_cst);
        if (state.waiters.load(.seq_cst) != 0) {
            // Broadcast so a newer-generation waiter cannot consume the only signal and strand an older-generation waiter.
            lockPthread(&state.mutex);
            const result = std.c.pthread_cond_broadcast(&state.condition);
            unlockPthread(&state.mutex);
            if (@backingInt(result) != 0) coldFail("waiter wake failed");
        }
    }
}

pub fn waitUntilChange(state: *State, expected_generation: Generation, timeout_ms: ?u64) bool {
    if (comptime is_windows) return waitWindows(state, expected_generation, timeout_ms);
    if (comptime is_linux) return waitFutex(state, expected_generation, timeout_ms);
    return waitDarwin(state, expected_generation, timeout_ms);
}

const max_wait_chunk_ms: u64 = std.math.maxInt(u32) - 1;

fn waitDarwin(state: *DarwinState, expected_generation: Generation, timeout_ms: ?u64) bool {
    const expected: u32 = @backingInt(expected_generation);
    if (state.generation_value.load(.acquire) != expected) return true;
    if (timeout_ms) |ms| if (ms == 0) return false;
    const deadline = if (timeout_ms) |ms| addMilliseconds(monotonicMs(), ms) else null;
    const timed_out: c_int = @intCast(@backingInt(std.posix.E.TIMEDOUT));
    lockPthread(&state.mutex);
    defer unlockPthread(&state.mutex);
    // Dekker pairing with wake(): increment waiters (seq_cst) before re-checking generation (seq_cst).
    _ = state.waiters.fetchAdd(1, .seq_cst);
    defer _ = state.waiters.fetchSub(1, .release);
    while (state.generation_value.load(.seq_cst) == expected) {
        if (deadline) |end| {
            // Re-read the clock after acquiring state.mutex so time spent contending on the lock counts against timeout_ms.
            const now = monotonicMs();
            if (now >= end) return false;
            const chunk = @min(end - now, max_wait_chunk_ms);
            var relative = millisecondsTimespec(chunk);
            const result = pthread_cond_timedwait_relative_np(&state.condition, &state.mutex, &relative);
            if (result != 0 and result != timed_out) coldFail("waiter wait failed");
        } else {
            const result = std.c.pthread_cond_wait(&state.condition, &state.mutex);
            if (@backingInt(result) != 0) coldFail("waiter wait failed");
        }
    }
    return true;
}

fn waitFutex(state: *FutexState, expected_generation: Generation, timeout_ms: ?u64) bool {
    const expected: u32 = @backingInt(expected_generation);
    if (state.generation_value.load(.acquire) != expected) return true;
    if (timeout_ms) |ms| if (ms == 0) return false;
    const initial_now = if (timeout_ms != null) monotonicMs() else 0;
    const deadline = if (timeout_ms) |ms| addMilliseconds(initial_now, ms) else null;
    // Dekker pairing with wake(): increment waiters (seq_cst) before re-checking generation (seq_cst).
    _ = state.waiters.fetchAdd(1, .seq_cst);
    defer _ = state.waiters.fetchSub(1, .release);
    var have_now = timeout_ms != null;
    var cached_now = initial_now;
    while (state.generation_value.load(.seq_cst) == expected) {
        var timeout: ?std.os.linux.timespec = null;
        if (deadline) |end| {
            const now = if (have_now) cached_now else monotonicMs();
            have_now = false;
            if (now >= end) return false;
            const chunk = @min(end - now, max_wait_chunk_ms);
            timeout = millisecondsTimespecLinux(chunk);
            cached_now = 0;
        }
        futexWait(&state.generation_value, expected, if (timeout) |*value| value else null);
    }
    return true;
}

fn waitWindows(state: *WindowsState, expected_generation: Generation, timeout_ms: ?u64) bool {
    const deadline = if (timeout_ms) |ms| addMilliseconds(monotonicMs(), ms) else null;
    const expected: u32 = @backingInt(expected_generation);
    const error_timeout: u32 = 1460; // ERROR_TIMEOUT returned by SleepConditionVariableSRW on timeout.
    AcquireSRWLockExclusive(&state.mutex);
    defer ReleaseSRWLockExclusive(&state.mutex);
    while (state.generation_value == expected) {
        const duration: u32 = if (deadline) |end| blk: {
            const now = monotonicMs();
            if (now >= end) return false;
            break :blk @intCast(@min(end - now, max_wait_chunk_ms));
        } else std.math.maxInt(u32);
        if (@backingInt(SleepConditionVariableSRW(&state.condition, &state.mutex, duration, 0)) == 0) {
            if (GetLastError() == error_timeout) continue;
            coldFail("waiter wait failed");
        }
    }
    return true;
}

/// Returns a monotonic timestamp in milliseconds for deadlines and elapsed-time checks.
///
/// Underlying OS clocks differ in suspend behavior and tick resolution: Darwin `CLOCK_MONOTONIC` and Windows `GetTickCount64` (10–16 ms typical resolution) advance during sleep; Linux `CLOCK_MONOTONIC` pauses during suspend.
pub fn monotonicMs() u64 {
    if (comptime is_windows) return GetTickCount64();
    if (comptime is_linux) {
        var now: std.os.linux.timespec = undefined;
        if (std.os.linux.clock_gettime(.MONOTONIC, &now) != 0) coldFail("monotonic clock unavailable");
        return timespecMillisecondsLinux(now);
    }
    var now: std.c.timespec = undefined;
    if (clock_gettime(@backingInt(std.c.CLOCK.MONOTONIC), &now) != 0) coldFail("monotonic clock unavailable");
    return timespecMilliseconds(now);
}

/// Sleeps the calling thread for at least `milliseconds`.
pub fn sleepMs(milliseconds: u64) void {
    if (comptime is_windows) {
        var remaining = milliseconds;
        while (remaining != 0) {
            const chunk: u32 = @intCast(@min(remaining, max_wait_chunk_ms));
            Sleep(chunk);
            remaining -= chunk;
        }
        return;
    }
    if (comptime is_linux) {
        var remaining = milliseconds;
        while (remaining != 0) {
            const chunk = @min(remaining, @as(u64, 86_400_000));
            var duration = millisecondsTimespecLinux(chunk);
            var interrupted: std.os.linux.timespec = undefined;
            while (true) {
                const result = std.os.linux.nanosleep(&duration, &interrupted);
                if (result == 0) break;
                if (result != linuxError(.INTR)) coldFail("thread sleep failed");
                duration = interrupted;
            }
            remaining -= chunk;
        }
        return;
    }
    var remaining = milliseconds;
    while (remaining != 0) {
        const chunk = @min(remaining, @as(u64, 86_400_000));
        var duration = millisecondsTimespec(chunk);
        var interrupted: std.c.timespec = undefined;
        while (nanosleep(&duration, &interrupted) != 0) {
            if (std.c.errno(-1) != .INTR) coldFail("thread sleep failed");
            duration = interrupted;
        }
        remaining -= chunk;
    }
}

fn addMilliseconds(start: u64, duration: u64) u64 {
    return std.math.add(u64, start, duration) catch std.math.maxInt(u64);
}

fn millisecondsTimespec(milliseconds: u64) std.c.timespec {
    const max_sec: u64 = std.math.maxInt(@FieldType(std.c.timespec, "sec"));
    return .{
        .sec = @intCast(@min(milliseconds / 1_000, max_sec)),
        .nsec = @intCast((milliseconds % 1_000) * 1_000_000),
    };
}

fn millisecondsTimespecLinux(milliseconds: u64) std.os.linux.timespec {
    const max_sec: u64 = std.math.maxInt(@FieldType(std.os.linux.timespec, "sec"));
    return .{
        .sec = @intCast(@min(milliseconds / 1_000, max_sec)),
        .nsec = @intCast((milliseconds % 1_000) * 1_000_000),
    };
}

fn timespecMilliseconds(value: std.c.timespec) u64 {
    if (value.sec < 0 or value.nsec < 0) coldFail("clock returned a negative timestamp");
    return @as(u64, @intCast(value.sec)) * 1_000 + @as(u64, @intCast(value.nsec)) / 1_000_000;
}

fn timespecMillisecondsLinux(value: std.os.linux.timespec) u64 {
    if (value.sec < 0 or value.nsec < 0) coldFail("clock returned a negative timestamp");
    return @as(u64, @intCast(value.sec)) * 1_000 + @as(u64, @intCast(value.nsec)) / 1_000_000;
}

fn linuxError(err: std.os.linux.E) usize {
    return @bitCast(-@as(isize, @backingInt(err)));
}

const OsUnfairLock = extern struct {
    opaque_value: u32 = 0,
};

extern "c" fn os_unfair_lock_lock(lock: *OsUnfairLock) void;
extern "c" fn os_unfair_lock_unlock(lock: *OsUnfairLock) void;
extern "c" fn os_unfair_lock_trylock(lock: *OsUnfairLock) bool;
extern "c" fn clock_gettime(clock: c_int, now: *std.c.timespec) c_int;
extern "c" fn nanosleep(duration: *const std.c.timespec, remaining: *std.c.timespec) c_int;
extern "c" fn pthread_cond_timedwait_relative_np(condition: *std.c.pthread_cond_t, mutex: *std.c.pthread_mutex_t, duration: *const std.c.timespec) c_int;

fn lockPthread(mutex: *std.c.pthread_mutex_t) void {
    if (@backingInt(std.c.pthread_mutex_lock(mutex)) != 0) coldFail("waiter lock failed");
}

fn unlockPthread(mutex: *std.c.pthread_mutex_t) void {
    if (@backingInt(std.c.pthread_mutex_unlock(mutex)) != 0) coldFail("waiter unlock failed");
}

fn futexWait(sequence: *std.atomic.Value(u32), expected: u32, timeout: ?*const std.os.linux.timespec) void {
    const result = std.os.linux.futex_4arg(sequence, .{ .cmd = .WAIT, .private = true }, expected, timeout);
    switch (std.os.linux.errno(result)) {
        .SUCCESS, .AGAIN, .INTR, .TIMEDOUT => {},
        else => coldFail("waiter futex wait failed"),
    }
}

fn futexWake(sequence: *std.atomic.Value(u32), count: u32) void {
    const result = std.os.linux.futex_3arg(sequence, .{ .cmd = .WAKE, .private = true }, count);
    if (std.os.linux.errno(result) != .SUCCESS) coldFail("waiter futex wake failed");
}

const windows = std.os.windows;
extern "kernel32" fn AcquireSRWLockExclusive(lock: *windows.SRWLOCK) callconv(.winapi) void;
extern "kernel32" fn ReleaseSRWLockExclusive(lock: *windows.SRWLOCK) callconv(.winapi) void;
extern "kernel32" fn TryAcquireSRWLockExclusive(lock: *windows.SRWLOCK) callconv(.winapi) windows.BOOLEAN;
extern "kernel32" fn WakeConditionVariable(condition: *windows.CONDITION_VARIABLE) callconv(.winapi) void;
extern "kernel32" fn WakeAllConditionVariable(condition: *windows.CONDITION_VARIABLE) callconv(.winapi) void;
extern "kernel32" fn SleepConditionVariableSRW(condition: *windows.CONDITION_VARIABLE, lock: *windows.SRWLOCK, milliseconds: u32, flags: u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;
