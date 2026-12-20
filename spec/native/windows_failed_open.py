"""Fault-inject Windows API calls in libserialport's actual open/close bodies.

The fake handles and API calls test cleanup on every initialization failure.
This runs on any C99 host; it is not a Windows driver integration test.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
source = (root / "serialport.c").read_text()
header = (root / "libserialport_internal.h").read_text()
functions = source[source.index("SP_API enum sp_return sp_open("):source.index("SP_API enum sp_return sp_flush(")]
checks = source[source.index("#define CHECK_PORT()"):source.index("#ifdef WIN32\n/** To be called")]
macros = header[header.index("/* Debug output macros."):header.index("SP_PRIV struct sp_port **list_append(")]

probe = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define _WIN32 1
#define SP_API
#define TRUE 1
#define FALSE 0
#define GENERIC_READ 1
#define GENERIC_WRITE 2
#define FILE_ATTRIBUTE_NORMAL 0
#define FILE_FLAG_OVERLAPPED 0
#define OPEN_EXISTING 0
#define EV_RXCHAR 1
#define EV_ERR 2
#define ERROR_SUCCESS 0
typedef uint32_t DWORD;
typedef int BOOL;
typedef intptr_t HANDLE;
typedef unsigned char BYTE;
#define INVALID_HANDLE_VALUE ((HANDLE)-1)

enum sp_return { SP_OK = 0, SP_ERR_ARG = -1, SP_ERR_FAIL = -2, SP_ERR_MEM = -3, SP_ERR_SUPP = -4 };
enum sp_mode { SP_MODE_READ = 1, SP_MODE_WRITE = 2, SP_MODE_READ_WRITE = 3 };
typedef struct { DWORD ReadIntervalTimeout, ReadTotalTimeoutMultiplier, ReadTotalTimeoutConstant;
                 DWORD WriteTotalTimeoutMultiplier, WriteTotalTimeoutConstant; } COMMTIMEOUTS;
typedef struct { HANDLE hEvent; } OVERLAPPED;
typedef int COMSTAT;
struct sp_port {
    char *name;
    HANDLE hdl;
    COMMTIMEOUTS timeouts;
    OVERLAPPED read_ovl, write_ovl, wait_ovl;
    BYTE *write_buf;
    DWORD write_buf_size;
    BOOL writing, wait_running, last_wait_thread_exited;
};
struct sp_port_config { int baudrate; };
struct port_data { struct { BOOL fBinary, fDsrSensitivity, fErrorChar, fNull, fAbortOnError; } dcb; };

static DWORD error_code;
static DWORD GetLastError(void) { return error_code; }
static void SetLastError(DWORD error) { error_code = error; }

/* Cleanup, error formatting and the debug callback all overwrite last error. */
static void log_message(const char *fmt, ...) { (void)fmt; SetLastError(999); }
static void (*sp_debug_handler)(const char *, ...) = log_message;
static char *sp_last_error_message(void) { SetLastError(998); return "error"; }
static void sp_free_error_message(char *message) { (void)message; SetLastError(997); }

static int fail_step, steps, handles, bad_closes;
static HANDLE fail_close;
static int api_step(void) { ++steps; SetLastError(100 + steps); return steps != fail_step; }
static HANDLE CreateFileA(const char *name, DWORD access, DWORD share, void *security,
                          DWORD creation, DWORD flags, HANDLE template) {
    (void)name; (void)access; (void)share; (void)security; (void)creation; (void)flags; (void)template;
    if (!api_step()) return INVALID_HANDLE_VALUE;
    handles |= 1;
    return 1;
}
static BOOL SetCommTimeouts(HANDLE h, COMMTIMEOUTS *t) { (void)h; (void)t; return api_step(); }
static HANDLE CreateEvent(void *s, BOOL m, BOOL i, void *n) {
    (void)s; (void)m; (void)i; (void)n;
    if (!api_step()) return 0;
    HANDLE h = steps - 1;
    handles |= 1 << (h - 1);
    return h;
}
static BOOL CloseHandle(HANDLE h) {
    SetLastError(996);
    if (h < 1 || h > 4 || !(handles & (1 << (h - 1)))) {
        ++bad_closes;
        return FALSE;
    }
    if (h == fail_close) return FALSE;
    handles &= ~(1 << (h - 1));
    return TRUE;
}
static BOOL SetCommMask(HANDLE h, DWORD mask) { (void)h; (void)mask; return api_step(); }
static enum sp_return restart_wait(struct sp_port *p) { (void)p; return api_step() ? SP_OK : SP_ERR_FAIL; }
static enum sp_return get_config(struct sp_port *p, struct port_data *d, struct sp_port_config *c) {
    (void)p; memset(d, 0, sizeof(*d)); c->baudrate = 9600;
    return api_step() ? SP_OK : SP_ERR_FAIL;
}
static BOOL ClearCommError(HANDLE h, DWORD *e, COMSTAT *s) { (void)h; (void)e; (void)s; return api_step(); }
static enum sp_return set_config(struct sp_port *p, struct port_data *d, const struct sp_port_config *c) {
    (void)p; (void)d; (void)c;
    return api_step() ? SP_OK : SP_ERR_FAIL;
}
static enum sp_return sp_close(struct sp_port *);
""" + macros + checks + functions + r"""

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "Step %d: failed %s\n", fail_step, #test); return 1; } } while (0)
int main(void) {
    /* Fail CreateFile, SetCommTimeouts, each CreateEvent, SetCommMask,
       restart_wait, get_config, ClearCommError and set_config. */
    for (fail_step = 1; fail_step <= 10; ++fail_step) {
        struct sp_port p = { .name = "COM1", .hdl = INVALID_HANDLE_VALUE };
        /* Poison the event handles so touching them before initialization fails. */
        p.read_ovl.hEvent = p.write_ovl.hEvent = p.wait_ovl.hEvent = 77;
        steps = handles = bad_closes = 0;
        CHECK(sp_open(&p, SP_MODE_READ_WRITE) == SP_ERR_FAIL);
        CHECK(GetLastError() == (DWORD)(100 + fail_step));
        CHECK(handles == 0);
        CHECK(bad_closes == 0);
        CHECK(p.hdl == INVALID_HANDLE_VALUE);

        /* The same port must also be reusable after failed initialization. */
        int original_failure = fail_step;
        fail_step = steps = 0;
        CHECK(sp_open(&p, SP_MODE_READ_WRITE) == SP_OK);
        CHECK(handles == 15);
        CHECK(sp_close(&p) == SP_OK);
        CHECK(handles == 0);
        CHECK(bad_closes == 0);
        fail_step = original_failure;
    }

    /* If closing one event fails, still clean up all other event handles
       and the buffer, and report the original error. */
    struct sp_port p = { .name = "COM1", .hdl = INVALID_HANDLE_VALUE };
    fail_step = steps = 0;
    CHECK(sp_open(&p, SP_MODE_READ_WRITE) == SP_OK);
    p.write_buf = malloc(60);
    p.write_buf_size = 60;
    CHECK(p.write_buf);
    fail_close = 2;
    CHECK(sp_close(&p) == SP_ERR_FAIL);
    CHECK(GetLastError() == 996);
    CHECK(handles == 2);
    CHECK(!p.write_buf && !p.write_buf_size);
    CHECK(p.hdl == INVALID_HANDLE_VALUE);
    return 0;
}
"""

with tempfile.TemporaryDirectory() as directory:
    binary = Path(directory) / "probe"
    subprocess.run([os.environ.get("CC", "cc"), "-std=c99", "-x", "c", "-", "-o", str(binary)],
                   input=probe, text=True, check=True)
    subprocess.run([str(binary)], check=True)
