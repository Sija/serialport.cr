"""Inject delayed and canceled nonblocking read completions.

The actual sp_nonblocking_read body is compiled with a mock Windows API.
A pending operation retains the destination until completion, mirroring
the overlapped ReadFile ownership contract.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

source = (Path(sys.argv[1]) / "serialport.c").read_text()
function = source[source.index("SP_API enum sp_return sp_nonblocking_read("):
                  source.index("SP_API enum sp_return sp_input_waiting(")]

probe = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <stddef.h>

#define _WIN32 1
#define SP_API
#define TRUE 1
#define FALSE 0
#define MAXDWORD UINT32_MAX
#define ERROR_IO_PENDING 997
#define ERROR_IO_INCOMPLETE 996
#define ERROR_OPERATION_ABORTED 995
#define ERROR_ACCESS_DENIED 5
#define CHECK(test) do { if (!(test)) { fprintf(stderr, "Failed: %s\n", #test); exit(1); } } while (0)
#define TRACE(...)
#define CHECK_OPEN_PORT()
#define DEBUG_FMT(...)
#define DEBUG(...)
#define RETURN_ERROR(err, msg) return (err)
#define RETURN_FAIL(msg) return SP_ERR_FAIL
#define RETURN_INT(count) return (count)
#define TRY(expr) do { enum sp_return rc = (expr); if (rc < 0) return rc; } while (0)

typedef uint32_t DWORD;
typedef int HANDLE;
typedef struct { DWORD ReadIntervalTimeout, ReadTotalTimeoutMultiplier, ReadTotalTimeoutConstant;
                 DWORD WriteTotalTimeoutMultiplier, WriteTotalTimeoutConstant; } COMMTIMEOUTS;
typedef struct { int unused; } OVERLAPPED;
enum sp_return { SP_OK = 0, SP_ERR_ARG = -1, SP_ERR_FAIL = -2 };
struct sp_port { HANDLE hdl; COMMTIMEOUTS timeouts; OVERLAPPED read_ovl; char *name; };

enum scenario { IMMEDIATE, PENDING, PENDING_EMPTY, CANCELED, FAILED };
static enum scenario mode;
static unsigned char *destination;
static DWORD error_code, received;
static int restarted;
static DWORD GetLastError(void) { return error_code; }

static int SetCommTimeouts(HANDLE h, COMMTIMEOUTS *settings) {
    (void)h;
    CHECK(settings->ReadIntervalTimeout == MAXDWORD);
    CHECK(!settings->ReadTotalTimeoutMultiplier && !settings->ReadTotalTimeoutConstant);
    return TRUE;
}
static enum sp_return set_read_timeouts(struct sp_port *port, DWORD interval,
                                       DWORD multiplier, DWORD constant) {
    COMMTIMEOUTS settings = port->timeouts;
    settings.ReadIntervalTimeout = interval;
    settings.ReadTotalTimeoutMultiplier = multiplier;
    settings.ReadTotalTimeoutConstant = constant;
    CHECK(SetCommTimeouts(port->hdl, &settings));
    port->timeouts = settings;
    return SP_OK;
}

static int ReadFile(HANDLE h, void *buf, DWORD count, DWORD *bytes, OVERLAPPED *ovl) {
    (void)h; (void)bytes; (void)ovl;
    CHECK(count > 0 && !destination);
    if (mode == FAILED) {
        error_code = ERROR_ACCESS_DENIED;
        return FALSE;
    }
    received = 0;
    if (mode == IMMEDIATE) {
        *(unsigned char *)buf = 42;
        received = 1;
        return TRUE;
    }
    destination = buf;
    error_code = ERROR_IO_PENDING;
    return FALSE;
}
static int GetOverlappedResult(HANDLE h, OVERLAPPED *ovl, DWORD *bytes, int wait) {
    (void)h; (void)ovl;
    if (destination) {
        if (!wait) {
            /* The syscall is still pending and still owns the caller's buffer. */
            error_code = ERROR_IO_INCOMPLETE;
            return FALSE;
        }
        if (mode == PENDING) {
            *destination = 42;
            received = 1;
        }
        destination = NULL;
        if (mode == CANCELED) {
            error_code = ERROR_OPERATION_ABORTED;
            return FALSE;
        }
    }
    *bytes = received;
    return TRUE;
}
static enum sp_return restart_wait_if_needed(struct sp_port *port, unsigned int bytes_read) {
    (void)port;
    CHECK(!destination && bytes_read == received);
    ++restarted;
    return SP_OK;
}

""" + function + r"""

int main(void) {
    struct sp_port port = {.name = "COM1"};
    for (mode = IMMEDIATE; mode <= FAILED; ++mode) {
        unsigned char buffer = 0;
        restarted = 0;
        enum sp_return rc = sp_nonblocking_read(&port, &buffer, 1);
        CHECK(!destination);
        switch (mode) {
        case IMMEDIATE:
        case PENDING:
            CHECK(rc == 1 && buffer == 42 && restarted == 1);
            break;
        case PENDING_EMPTY:
            CHECK(rc == 0 && buffer == 0 && restarted == 1);
            break;
        case CANCELED:
            CHECK(rc == SP_ERR_FAIL && GetLastError() == ERROR_OPERATION_ABORTED && !restarted);
            break;
        case FAILED:
            CHECK(rc == SP_ERR_FAIL && GetLastError() == ERROR_ACCESS_DENIED && !restarted);
            break;
        }
    }
    return 0;
}
"""

with tempfile.TemporaryDirectory() as directory:
    binary = Path(directory) / "probe"
    subprocess.run([os.environ.get("CC", "cc"), "-std=c99", "-x", "c", "-", "-o", str(binary)],
                   input=probe, text=True, check=True)
    subprocess.run([str(binary)], check=True)
