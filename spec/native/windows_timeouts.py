"""Inject SetCommTimeouts failures into the actual Windows timeout paths.

A fake driver tracks applied state separately from libserialport's cache.
The C harness exercises both read and write settings without Windows.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

source = (Path(sys.argv[1]) / "serialport.c").read_text()
cases = (
    ("blocking_write", "remaining_ms", "WriteTotalTimeoutConstant", "set_write_timeout"),
    ("nonblocking_write", "unused", "WriteTotalTimeoutConstant", "set_write_timeout"),
    ("blocking_read", "timeout_ms", "ReadIntervalTimeout", "set_read_timeouts"),
    ("blocking_read_next", "timeout_val", "ReadIntervalTimeout", "set_read_timeouts"),
    ("nonblocking_read", "unused", "ReadIntervalTimeout", "set_read_timeouts"),
)

# Compile the actual call sites and any shared native helper, but not unrelated IO.
functions = ""
if "static enum sp_return set_io_timeouts(" in source:
    functions = source[source.index("static enum sp_return set_io_timeouts("):
                       source.index("static enum sp_return await_write_completion(")]
for name, argument, field, helper in cases:
    start = source.index(f"SP_API enum sp_return sp_{name}(")
    next_function = source.find("SP_API enum sp_return ", start + 1)
    body = source[start:next_function]
    if f"TRY({helper}(" in body:
        block = body[body.index(f"TRY({helper}("):].split(";", 1)[0] + ";"
    else:
        block = body[body.index(f"if (port->timeouts.{field} !="):].split("}", 1)[0] + "}"
    functions += f"\nstatic enum sp_return {name}(struct sp_port *port, DWORD {argument}) {{\n{block}\nreturn SP_OK;\n}}\n"

probe = r"""
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint32_t DWORD;
typedef int HANDLE;
typedef int SRWLOCK;
typedef struct { DWORD ReadIntervalTimeout, ReadTotalTimeoutMultiplier, ReadTotalTimeoutConstant;
                 DWORD WriteTotalTimeoutMultiplier, WriteTotalTimeoutConstant; } COMMTIMEOUTS;
struct sp_port { HANDLE hdl; COMMTIMEOUTS timeouts; SRWLOCK timeouts_lock; };
enum sp_return { SP_OK = 0, SP_ERR_FAIL = -2 };
#define MAXDWORD UINT32_MAX
#define CHECK(test) do { if (!(test)) { fprintf(stderr, "Failed: %s\n", #test); exit(1); } } while (0)
#define RETURN_FAIL(msg) return SP_ERR_FAIL
#define RETURN_OK() return SP_OK
#define TRY(expr) do { enum sp_return rc = (expr); if (rc < 0) return rc; } while (0)

static DWORD error_code;
static DWORD GetLastError(void) { return error_code; }
static void SetLastError(DWORD error) { error_code = error; }

static void AcquireSRWLockExclusive(SRWLOCK *lock) { CHECK(!*lock); *lock = 1; }
static void ReleaseSRWLockExclusive(SRWLOCK *lock) { CHECK(*lock); *lock = 0; SetLastError(999); }

static struct sp_port *current;
static COMMTIMEOUTS applied;
static int failed, calls;
static int SetCommTimeouts(HANDLE handle, COMMTIMEOUTS *settings) {
    (void)handle;
    ++calls;
    /* The driver must see a distinct proposal while the old cache is
       still visible. The lock protects this interval from another IO path. */
    CHECK(settings != &current->timeouts);
    CHECK(current->timeouts_lock && memcmp(&current->timeouts, &applied, sizeof(applied)) == 0);
    if (failed) {
        SetLastError(123);
        return 0;
    }
    applied = *settings;
    return 1;
}
""" + functions + r"""

int main(void) {
    typedef enum sp_return (*Operation)(struct sp_port *, DWORD);
    Operation operations[] = { blocking_write, nonblocking_write, blocking_read,
                               blocking_read_next, nonblocking_read };
    COMMTIMEOUTS targets[] = {
        {7, 8, 9, 0, 42}, {7, 8, 9, 0, 0},
        {0, 0, 42, 0, 10}, {MAXDWORD, MAXDWORD, 42, 0, 10},
        {MAXDWORD, 0, 0, 0, 10}
    };
    for (size_t i = 0; i < sizeof(operations)/sizeof(operations[0]); ++i) {
        COMMTIMEOUTS initial = {7, 8, 9, 0, 10};
        struct sp_port port = {.timeouts = initial};
        current = &port;
        applied = initial;
        failed = 1;
        calls = 0;
        CHECK(operations[i](&port, 42) == SP_ERR_FAIL);
        CHECK(GetLastError() == 123);
        CHECK(memcmp(&port.timeouts, &initial, sizeof(initial)) == 0);
        CHECK(memcmp(&applied, &initial, sizeof(initial)) == 0);
        CHECK(calls == 1 && !port.timeouts_lock);

        failed = 0;
        CHECK(operations[i](&port, 42) == SP_OK);
        CHECK(memcmp(&port.timeouts, &targets[i], sizeof(initial)) == 0);
        CHECK(memcmp(&applied, &targets[i], sizeof(initial)) == 0);
        CHECK(calls == 2 && !port.timeouts_lock);

        CHECK(operations[i](&port, 42) == SP_OK);
        CHECK(calls == 2 && !port.timeouts_lock);
    }
    return 0;
}
"""

with tempfile.TemporaryDirectory() as directory:
    binary = Path(directory) / "probe"
    subprocess.run([os.environ.get("CC", "cc"), "-std=c99", "-x", "c", "-", "-o", str(binary)],
                   input=probe, text=True, check=True)
    subprocess.run([str(binary)], check=True)
