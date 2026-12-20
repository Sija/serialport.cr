"""Exercise Windows blocking writes against a deterministic native clock.

Compile the patched write implementation with mocked Windows wait and
completion calls. No serial hardware or actual days-long
waits are necessary.
"""
from native_probe import extract, read_source, run_probe

source = read_source()
functions = extract(source, "SP_API enum sp_return sp_drain(", "SP_API enum sp_return sp_nonblocking_write(")
functions += extract(source, "SP_API enum sp_return sp_nonblocking_write(", "\n}\n") + "\n}\n"

probe = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#define ERROR_WRITE_FAULT 29
#define ERROR_IO_INCOMPLETE 996
#define min(a,b) ((a) < (b) ? (a) : (b))
#define HasOverlappedIoCompleted(ovl) (!busy)

#define _WIN32 1
#define SP_API
#define TRUE 1
#define FALSE 0
#define MAXDWORD UINT32_MAX
#define INFINITE MAXDWORD
#define WAIT_OBJECT_0 0
#define WAIT_TIMEOUT 258
#define WAIT_FAILED MAXDWORD
#define ERROR_IO_PENDING 997
#define ERROR_SEM_TIMEOUT 121
#define ERROR_ACCESS_DENIED 5
#define WRITEFILE_MAX_SIZE 4
#define TRACE(...)
#define DEBUG(...)
#define DEBUG_FMT(...)
#define CHECK_OPEN_PORT()
#define RETURN_OK() return SP_OK
#define RETURN_INT(n) return (n)
#define RETURN_FAIL(msg) return SP_ERR_FAIL
#define RETURN_ERROR(err, msg) return (err)
#define TRY(call) do { int rc = (call); if (rc < 0) return rc; } while (0)
#define CHECK(test) do { if (!(test)) { fprintf(stderr, "Failed: %s\n", #test); return 1; } } while (0)

typedef uint32_t DWORD;
typedef int BOOL;
typedef intptr_t HANDLE;
typedef struct { int64_t QuadPart; } LARGE_INTEGER;
typedef struct { HANDLE hEvent; } OVERLAPPED;
typedef struct {
    DWORD ReadIntervalTimeout, ReadTotalTimeoutMultiplier, ReadTotalTimeoutConstant;
    DWORD WriteTotalTimeoutMultiplier, WriteTotalTimeoutConstant;
} COMMTIMEOUTS;
struct sp_port {
    HANDLE hdl;
    OVERLAPPED write_ovl;
    BOOL writing;
    int timeouts_lock;
    COMMTIMEOUTS timeouts;
    unsigned char *write_buf;
    DWORD write_buf_size, pending_write_size;
};
enum sp_return { SP_OK = 0, SP_ERR_ARG = -1, SP_ERR_FAIL = -2 };

static DWORD transferred, completion_limit;
static int submit_pending, setup_ticks, correction_ticks, settings_calls, fail_correction;
static enum sp_return await_write_completion(struct sp_port *port);
static int busy, flushes;
static DWORD submission_error, completion_error;
static int event_signaled, event_signals;
static BOOL FlushFileBuffers(HANDLE h) { (void)h; ++flushes; return TRUE; }
static void AcquireSRWLockExclusive(int *lock) { ++*lock; }
static void ReleaseSRWLockExclusive(int *lock) { --*lock; }
static int64_t ticks, previous_completion, first_write_ticks, frequency;
static int frequency_calls;
static int signal_error, previous_completed, waits, writes, completions, premature_waits;
static DWORD wait_ms[4], write_ms[4], error_code;
static BOOL QueryPerformanceFrequency(LARGE_INTEGER *value) {
    ++frequency_calls;
    value->QuadPart = frequency;
    return TRUE;
}
static BOOL QueryPerformanceCounter(LARGE_INTEGER *value) {
    value->QuadPart = ticks;
    return TRUE;
}
static void SetLastError(DWORD error) { error_code = error; }
static DWORD GetLastError(void) { return error_code; }
static BOOL SetEvent(HANDLE event) {
    (void)event;
    ++event_signals;
    event_signaled = 1;
    SetLastError(0); /* Ensure the caller saves the original error. */
    return TRUE;
}
static DWORD WaitForSingleObject(HANDLE h, DWORD ms) {
    (void)h;
    if (waits >= 4) return WAIT_FAILED;
    wait_ms[waits++] = ms;
    if (signal_error) return WAIT_FAILED;
    int64_t interval_ticks = (frequency / 1000) * ms +
        ((frequency % 1000) * ms + 999) / 1000;
    if (ms == INFINITE || interval_ticks >= previous_completion - ticks) {
        ticks = previous_completion;
        previous_completed = 1;
        return WAIT_OBJECT_0;
    }
    ticks += interval_ticks;
    return WAIT_TIMEOUT;
}
static BOOL GetOverlappedResult(HANDLE h, OVERLAPPED *ovl, DWORD *size, BOOL wait) {
    (void)h; (void)ovl;
    if (writes) {
        if (busy && !wait) {
            error_code = ERROR_IO_INCOMPLETE;
            return FALSE;
        }
        busy = 0;
    } else {
        ++completions;
        if (!previous_completed) {
            /* Simulate an unbounded wait by advancing the clock to completion. */
            ++premature_waits;
            if (!wait) return FALSE;
            ticks = previous_completion;
            previous_completed = 1;
        }
    }
    event_signaled = 1;
    if (completion_error) {
        error_code = completion_error;
        return FALSE;
    }
    *size = min(transferred, completion_limit);
    return TRUE;
}
static BOOL SetCommTimeouts(HANDLE h, COMMTIMEOUTS *settings) {
    (void)h; (void)settings;
    ++settings_calls;
    ticks += settings_calls == 1 ? setup_ticks : correction_ticks;
    if (fail_correction && settings_calls == 2) {
        SetLastError(123);
        return FALSE;
    }
    return TRUE;
}
static struct sp_port *active_port;
static BOOL WriteFile(HANDLE h, const void *buf, DWORD size, DWORD *written, OVERLAPPED *ovl) {
    (void)h; (void)buf; (void)size; (void)written; (void)ovl;
    if (writes >= 4) return FALSE;
    write_ms[writes++] = active_port->timeouts.WriteTotalTimeoutConstant;
    if (writes == 1) ticks += first_write_ticks;
    transferred = size;
    event_signaled = 0;
    if (submission_error) {
        error_code = submission_error;
        return FALSE;
    }
    if (submit_pending) {
        error_code = ERROR_IO_PENDING;
        return FALSE;
    }
    return TRUE;
}
""" + functions + r"""

static struct sp_port port;

static void reset(BOOL writing, int64_t completes_at) {
    static unsigned char buffer[4];
    port = (struct sp_port){
        .writing = writing, .pending_write_size = writing ? 2 : 0,
        .write_buf = buffer, .write_buf_size = sizeof(buffer)
    };
    busy = flushes = 0;
    submission_error = completion_error = 0;
    event_signaled = !writing;
    event_signals = 0;
    active_port = &port;
    previous_completion = completes_at;
    previous_completed = !writing;
    transferred = port.pending_write_size;
    completion_limit = MAXDWORD;
    submit_pending = setup_ticks = correction_ticks = settings_calls = fail_correction = 0;
    error_code = 0;
    ticks = first_write_ticks = 0;
    frequency = 1000000;
    frequency_calls = 0;
    waits = writes = completions = premature_waits = signal_error = 0;
}

int main(void) {
    const char data[8] = {0};

    reset(FALSE, 0);
    completion_limit = 2;
    CHECK(sp_nonblocking_write(&port, data, 4) == 2 && !port.writing);

    reset(FALSE, 0);
    busy = submit_pending = 1;
    CHECK(sp_nonblocking_write(&port, data, 4) == 4 && port.writing);
    CHECK(!event_signaled && !event_signals);
    CHECK(sp_nonblocking_write(&port, data, 4) == 0 && writes == 1);
    busy = 0;
    completion_error = 123;
    CHECK(sp_nonblocking_write(&port, data, 4) == SP_ERR_FAIL && !port.writing);
    CHECK(error_code == 123 && writes == 1);

    reset(FALSE, 0);
    busy = submit_pending = 1;
    CHECK(sp_nonblocking_write(&port, data, 4) == 4);
    completion_error = 123;
    CHECK(sp_drain(&port) == SP_ERR_FAIL && !port.writing && !flushes);

    reset(FALSE, 0);
    busy = submit_pending = 1;
    completion_limit = 2;
    CHECK(sp_nonblocking_write(&port, data, 4) == 4);
    CHECK(sp_drain(&port) == SP_ERR_FAIL && error_code == ERROR_WRITE_FAULT);

    reset(FALSE, 0);
    busy = submit_pending = 1;
    CHECK(sp_nonblocking_write(&port, data, 4) == 4);
    CHECK(sp_drain(&port) == SP_OK && !port.writing && flushes == 1);

    for (int pending = 0; pending <= 1; ++pending) {
        reset(FALSE, 0);
        completion_limit = 2;
        submit_pending = pending;
        CHECK(sp_blocking_write(&port, data, 4, 10) == 2 && writes == 1);

        reset(FALSE, 0);
        completion_limit = 0;
        submit_pending = pending;
        CHECK(sp_blocking_write(&port, data, 4, 10) == 0 && writes == 1);
    }

    /* Both immediate and delayed completions may fail. Only a finite
       request interprets ERROR_SEM_TIMEOUT as a transfer timeout. */
    for (int finite = 0; finite <= 1; ++finite) {
        DWORD timeout = finite ? 10 : 0;
        for (int pending = 0; pending <= 1; ++pending) {
            reset(FALSE, 0);
            submit_pending = pending;
            busy = pending;
            completion_error = ERROR_SEM_TIMEOUT;
            CHECK(sp_blocking_write(&port, data, 4, timeout) == (finite ? 0 : SP_ERR_FAIL));
            CHECK(error_code == ERROR_SEM_TIMEOUT && !port.writing && writes == 1);
            CHECK(event_signaled && !event_signals);

            reset(FALSE, 0);
            submit_pending = pending;
            busy = pending;
            completion_error = ERROR_ACCESS_DENIED;
            CHECK(sp_blocking_write(&port, data, 4, timeout) == SP_ERR_FAIL);
            CHECK(error_code == ERROR_ACCESS_DENIED && !port.writing && writes == 1);
            CHECK(event_signaled && !event_signals);
        }

        reset(FALSE, 0);
        submission_error = ERROR_ACCESS_DENIED;
        CHECK(sp_blocking_write(&port, data, 4, timeout) == SP_ERR_FAIL);
        CHECK(error_code == ERROR_ACCESS_DENIED && !port.writing && writes == 1);
        CHECK(event_signaled && event_signals == 1);
    }

    reset(FALSE, 0);
    submission_error = ERROR_ACCESS_DENIED;
    CHECK(sp_nonblocking_write(&port, data, 4) == SP_ERR_FAIL);
    CHECK(error_code == ERROR_ACCESS_DENIED && !port.writing && writes == 1);
    CHECK(event_signaled && event_signals == 1);

    /* Account for setup time without chasing a moving deadline forever. */
    reset(FALSE, 0);
    setup_ticks = 9000;
    CHECK(sp_blocking_write(&port, data, 4, 10) == 4);
    CHECK(writes == 1 && write_ms[0] == 1 && settings_calls == 2);

    reset(FALSE, 0);
    setup_ticks = 999;
    CHECK(sp_blocking_write(&port, data, 4, 10) == 4);
    CHECK(settings_calls == 1 && write_ms[0] == 10);

    reset(FALSE, 0);
    setup_ticks = 9000;
    correction_ticks = 1000;
    CHECK(sp_blocking_write(&port, data, 4, 10) == 0 && writes == 0);

    reset(FALSE, 0);
    setup_ticks = 5000;
    fail_correction = 1;
    CHECK(sp_blocking_write(&port, data, 4, 10) == SP_ERR_FAIL && !writes);
    CHECK(error_code == 123 && port.timeouts.WriteTotalTimeoutConstant == 10);

    reset(FALSE, 0);
    setup_ticks = 10000;
    CHECK(sp_blocking_write(&port, data, 4, 10) == 0 && writes == 0);

    reset(TRUE, 20000);
    CHECK(sp_blocking_write(&port, data, 4, 10) == 0);
    CHECK(port.writing && waits == 1 && writes == 0 && completions == 0);
    CHECK(wait_ms[0] == 10 && ticks == 10000);
    /* The unfinished write stays owned by the port and can be awaited again. */
    CHECK(sp_blocking_write(&port, data, 4, 20) == 4);
    CHECK(!port.writing && waits == 2 && completions == 1 && writes == 1);
    CHECK(write_ms[0] == 10);

    /* Timing out while waiting does not consume an earlier write's
       failure. The next call must report it before submitting more data. */
    for (int failed = 0; failed <= 1; ++failed) {
        reset(TRUE, 15000);
        completion_error = failed ? ERROR_SEM_TIMEOUT : 0;
        completion_limit = 1;
        CHECK(sp_blocking_write(&port, data, 4, 10) == 0);
        CHECK(port.writing && !completions && !writes);
        CHECK(sp_blocking_write(&port, data, 4, 10) == SP_ERR_FAIL);
        CHECK(error_code == (failed ? ERROR_SEM_TIMEOUT : ERROR_WRITE_FAULT));
        CHECK(!port.writing && completions == 1 && !writes);
        completion_error = 0;
        completion_limit = MAXDWORD;
        CHECK(sp_blocking_write(&port, data, 4, 10) == 4 && writes == 1);
    }

    reset(TRUE, 8500);
    CHECK(sp_blocking_write(&port, data, 4, 10) == 4);
    CHECK(!port.writing && waits == 1 && completions == 1 && premature_waits == 0);
    CHECK(write_ms[0] == 2);

    reset(TRUE, 10000);
    CHECK(sp_blocking_write(&port, data, 4, 10) == 0);
    CHECK(!port.writing && writes == 0);

    reset(FALSE, 0);
    first_write_ticks = 9500;
    CHECK(sp_blocking_write(&port, data, 8, 10) == 8);
    CHECK(writes == 2 && write_ms[0] == 10 && write_ms[1] == 1);

    reset(FALSE, 0);
    first_write_ticks = 10000;
    CHECK(sp_blocking_write(&port, data, 8, 10) == 4);
    CHECK(writes == 1);

    reset(TRUE, (int64_t)MAXDWORD * 1000 - 500);
    CHECK(sp_blocking_write(&port, data, 4, MAXDWORD) == 4);
    CHECK(waits == 2 && wait_ms[0] == MAXDWORD - 1 && wait_ms[1] == 1);
    CHECK(write_ms[0] == 1);

    reset(TRUE, 20000);
    CHECK(sp_blocking_write(&port, data, 4, 0) == 4);
    CHECK(!port.writing && completions == 1 && write_ms[0] == 0);
    CHECK(frequency_calls == 0);

    /* A counter frequency not divisible by 1000 must not truncate
       a long duration or lose a last fractional millisecond. */
    reset(FALSE, 0);
    frequency = 3579545;
    first_write_ticks = frequency * 9999 / 1000;
    CHECK(sp_blocking_write(&port, data, 8, 10000) == 8);
    CHECK(writes == 2 && write_ms[0] == 10000 && write_ms[1] == 2);
    CHECK(frequency_calls == 1);

    /* Large frequencies and maximum durations must not overflow an
       absolute deadline or a ticks-to-milliseconds product. */
    reset(FALSE, 0);
    frequency = INT64_MAX;
    first_write_ticks = frequency / 2 + 1;
    CHECK(sp_blocking_write(&port, data, 8, 1000) == 8);
    CHECK(writes == 2 && write_ms[0] == 1000 && write_ms[1] == 500);
    CHECK(frequency_calls == 1);

    reset(FALSE, 0);
    frequency = INT64_C(10000000000);
    first_write_ticks = frequency * 10;
    CHECK(sp_blocking_write(&port, data, 8, MAXDWORD) == 8);
    CHECK(writes == 2 && write_ms[0] == MAXDWORD && write_ms[1] == MAXDWORD - 10000);
    CHECK(frequency_calls == 1);

    reset(TRUE, (int64_t)3579545 * MAXDWORD / 1000 - 1);
    frequency = 3579545;
    CHECK(sp_blocking_write(&port, data, 4, MAXDWORD) == 4);
    CHECK(waits == 2 && wait_ms[0] == MAXDWORD - 1 && wait_ms[1] == 1);
    CHECK(write_ms[0] == 1 && frequency_calls == 1);

    reset(TRUE, 20000);
    signal_error = 1;
    CHECK(sp_blocking_write(&port, data, 4, 10) == SP_ERR_FAIL);
    CHECK(port.writing && writes == 0 && completions == 0);

    return 0;
}
"""

run_probe(probe)
