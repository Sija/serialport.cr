"""Exercise Windows blocking writes against a deterministic native clock.

Compile the upstream write implementation and timing functions with mocked
Windows wait and completion calls. No serial hardware or actual days-long
waits are necessary.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
source = (root / "serialport.c").read_text()
timing = (root / "timing.c").read_text()
header = (root / "libserialport_internal.h").read_text()
functions = "#ifdef _WIN32\n" + source[source.index("static enum sp_return await_write_completion("):
                   source.index("SP_API enum sp_return sp_nonblocking_write(")]
clock = timing[timing.index("SP_PRIV void time_get("):]
definitions = header[header.index("struct time {"):header.index("SP_PRIV void time_get(")]

probe = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdbool.h>
#include <stddef.h>

#define _WIN32 1
#define SP_PRIV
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
typedef struct { DWORD WriteTotalTimeoutConstant; } COMMTIMEOUTS;
struct timeval { long tv_sec, tv_usec; };
struct sp_port { HANDLE hdl; OVERLAPPED write_ovl; BOOL writing; COMMTIMEOUTS timeouts; };
enum sp_return { SP_OK = 0, SP_ERR_ARG = -1, SP_ERR_FAIL = -2 };

static int64_t ticks, previous_completion, first_write_ticks;
static int signal_error, previous_completed, waits, writes, completions, premature_waits;
static DWORD wait_ms[4], write_ms[4], error_code;
static BOOL QueryPerformanceFrequency(LARGE_INTEGER *value) {
    value->QuadPart = 1000000;
    return TRUE;
}
static BOOL QueryPerformanceCounter(LARGE_INTEGER *value) {
    value->QuadPart = ticks;
    return TRUE;
}
static DWORD GetLastError(void) { return error_code; }
static DWORD WaitForSingleObject(HANDLE h, DWORD ms) {
    (void)h;
    if (waits >= 4) return WAIT_FAILED;
    wait_ms[waits++] = ms;
    if (signal_error) return WAIT_FAILED;
    if (ms == INFINITE || ticks + (int64_t)ms * 1000 >= previous_completion) {
        ticks = previous_completion;
        previous_completed = 1;
        return WAIT_OBJECT_0;
    }
    ticks += (int64_t)ms * 1000;
    return WAIT_TIMEOUT;
}
static BOOL GetOverlappedResult(HANDLE h, OVERLAPPED *ovl, DWORD *size, BOOL wait) {
    (void)h; (void)ovl;
    ++completions;
    if (!previous_completed) {
        /* Simulate an unbounded wait by advancing the clock to completion. */
        ++premature_waits;
        if (!wait) return FALSE;
        ticks = previous_completion;
        previous_completed = 1;
    }
    *size = 2;
    return TRUE;
}
static BOOL SetCommTimeouts(HANDLE h, COMMTIMEOUTS *settings) {
    (void)h; (void)settings;
    return TRUE;
}
/* Use the transaction helper signature if the timeout patch precedes this one.
 * Its failure paths are independently tested by windows_timeouts.py. */
static enum sp_return set_write_timeout(struct sp_port *port, DWORD ms) {
    COMMTIMEOUTS settings = port->timeouts;
    settings.WriteTotalTimeoutConstant = ms;
    if (!SetCommTimeouts(port->hdl, &settings)) return SP_ERR_FAIL;
    port->timeouts = settings;
    return SP_OK;
}
static struct sp_port *active_port;
static BOOL WriteFile(HANDLE h, const void *buf, DWORD size, DWORD *written, OVERLAPPED *ovl) {
    (void)h; (void)buf; (void)size; (void)written; (void)ovl;
    if (writes >= 4) return FALSE;
    write_ms[writes++] = active_port->timeouts.WriteTotalTimeoutConstant;
    if (writes == 1) ticks += first_write_ticks;
    return TRUE;
}
""" + definitions + clock + functions + r"""

static struct sp_port port;

static void reset(BOOL writing, int64_t completes_at) {
    port = (struct sp_port){ .writing = writing };
    active_port = &port;
    previous_completion = completes_at;
    previous_completed = !writing;
    ticks = first_write_ticks = 0;
    waits = writes = completions = premature_waits = signal_error = 0;
}

int main(void) {
    const char data[8] = {0};

    reset(TRUE, 20000);
    CHECK(sp_blocking_write(&port, data, 4, 10) == 0);
    CHECK(port.writing && waits == 1 && writes == 0 && completions == 0);
    CHECK(wait_ms[0] == 10 && ticks == 10000);
    /* The unfinished write stays owned by the port and can be awaited again. */
    CHECK(sp_blocking_write(&port, data, 4, 20) == 4);
    CHECK(!port.writing && waits == 2 && completions == 1 && writes == 1);
    CHECK(write_ms[0] == 10);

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

    reset(TRUE, 20000);
    signal_error = 1;
    CHECK(sp_blocking_write(&port, data, 4, 10) == SP_ERR_FAIL);
    CHECK(port.writing && writes == 0 && completions == 0);

    return 0;
}
"""

with tempfile.TemporaryDirectory() as directory:
    binary = Path(directory) / "probe"
    subprocess.run([os.environ.get("CC", "cc"), "-std=c99", "-x", "c", "-", "-o", str(binary)],
                   input=probe, text=True, check=True)
    subprocess.run([str(binary)], check=True)
