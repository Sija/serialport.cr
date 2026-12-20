"""Fault-inject Windows API calls in libserialport's actual open/close bodies.

The fake handles and API calls test cleanup on every initialization failure.
This runs on any C99 host; it is not a Windows driver integration test.
"""
from native_probe import extract, read_source, run_probe

source = read_source()
header = read_source("libserialport_internal.h")
functions = extract(source, "SP_API enum sp_return sp_open(", "SP_API enum sp_return sp_drain(")
checks = extract(source, "#define CHECK_PORT()", "#ifdef WIN32\n/** To be called")
macros = extract(header, "/* Debug output macros.", "SP_PRIV struct sp_port **list_append(")

probe = r"""
#include <stdbool.h>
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
#define ERROR_OPERATION_ABORTED 995
#define ERROR_NOT_FOUND 1168
#define ERROR_ACCESS_DENIED 5
#define PURGE_RXCLEAR 8
#define PURGE_TXCLEAR 4
typedef uint32_t DWORD;
typedef int BOOL;
typedef intptr_t HANDLE;
typedef unsigned char BYTE;
#define INVALID_HANDLE_VALUE ((HANDLE)-1)

enum sp_return { SP_OK = 0, SP_ERR_ARG = -1, SP_ERR_FAIL = -2, SP_ERR_MEM = -3, SP_ERR_SUPP = -4 };
enum sp_buffer { SP_BUF_INPUT = 1, SP_BUF_OUTPUT = 2, SP_BUF_BOTH = 3 };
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
    DWORD write_buf_size, deferred_read_error;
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
static int pending, canceled, completions, purged, bad_io;
static DWORD cancel_error;
#define HasOverlappedIoCompleted(ovl) (!(pending & (1 << (ovl)->hEvent)))
static BOOL CancelIoEx(HANDLE h, OVERLAPPED *ovl) {
    if (h != 1 || (ovl->hEvent != 3 && ovl->hEvent != 4) ||
            !(pending & (1 << ovl->hEvent))) {
        ++bad_io;
        SetLastError(ERROR_ACCESS_DENIED);
        return FALSE;
    }
    canceled |= 1 << ovl->hEvent;
    if (cancel_error) {
        SetLastError(cancel_error);
        return FALSE;
    }
    return TRUE;
}
static BOOL GetOverlappedResult(HANDLE h, OVERLAPPED *ovl, DWORD *size, BOOL wait) {
    if (h != 1 || !wait || !(pending & (1 << ovl->hEvent)) ||
            !(canceled & (1 << ovl->hEvent))) {
        ++bad_io;
        return FALSE;
    }
    pending &= ~(1 << ovl->hEvent);
    ++completions;
    *size = 0;
    if (cancel_error == ERROR_NOT_FOUND) return TRUE;
    SetLastError(ERROR_OPERATION_ABORTED);
    return FALSE;
}
static BOOL PurgeComm(HANDLE h, DWORD flags) {
    if (h != 1 || ((flags & PURGE_TXCLEAR) && (pending & (1 << 3)))) {
        ++bad_io;
        return FALSE;
    }
    purged |= flags;
    return TRUE;
}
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
    if ((h == 1 && pending) || (pending & (1 << h))) ++bad_io;
    if (h == fail_close) return FALSE;
    handles &= ~(1 << (h - 1));
    return TRUE;
}
static BOOL SetCommMask(HANDLE h, DWORD mask) { (void)h; (void)mask; return api_step(); }
static enum sp_return restart_wait(struct sp_port *p) {
    if (!api_step()) return SP_ERR_FAIL;
    p->wait_running = TRUE;
    pending |= 1 << p->wait_ovl.hEvent;
    return SP_OK;
}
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
        p.deferred_read_error = ERROR_ACCESS_DENIED;
        p.wait_running = p.writing = TRUE;
        steps = handles = bad_closes = bad_io = pending = canceled = completions = 0;
        CHECK(sp_open(&p, SP_MODE_READ_WRITE) == SP_ERR_FAIL);
        CHECK(GetLastError() == (DWORD)(100 + fail_step));
        if (fail_step > 1) CHECK(p.deferred_read_error == ERROR_SUCCESS);
        CHECK(handles == 0);
        CHECK(bad_closes == 0);
        CHECK(!pending && !bad_io);
        CHECK(p.hdl == INVALID_HANDLE_VALUE);

        /* The same port must also be reusable after failed initialization. */
        int original_failure = fail_step;
        fail_step = steps = 0;
        CHECK(sp_open(&p, SP_MODE_READ_WRITE) == SP_OK);
        CHECK(handles == 15);
        CHECK(sp_close(&p) == SP_OK);
        CHECK(handles == 0);
        CHECK(bad_closes == 0);
        CHECK(!pending && !bad_io);
        fail_step = original_failure;
    }

    /* A prior async write and the receive wait must be settled before close.
       A cancellation racing with eventual completion is not an error. */
    for (int race = 0; race < 2; ++race) {
        struct sp_port p = { .name = "COM1", .hdl = INVALID_HANDLE_VALUE };
        fail_step = steps = completions = canceled = 0;
        CHECK(sp_open(&p, SP_MODE_READ_WRITE) == SP_OK);
        p.writing = TRUE;
        pending |= 1 << p.write_ovl.hEvent;
        cancel_error = race ? ERROR_NOT_FOUND : ERROR_SUCCESS;
        CHECK(sp_close(&p) == SP_OK);
        CHECK(!pending && !handles && !bad_io && !p.writing && !p.wait_running);
        CHECK(completions == 2);
    }

    /* Even an unexpected cancellation error must not permit early free. */
    {
        struct sp_port p = { .name = "COM1", .hdl = INVALID_HANDLE_VALUE };
        fail_step = steps = completions = canceled = 0;
        CHECK(sp_open(&p, SP_MODE_READ_WRITE) == SP_OK);
        p.writing = TRUE;
        pending |= 1 << p.write_ovl.hEvent;
        cancel_error = ERROR_ACCESS_DENIED;
        CHECK(sp_close(&p) == SP_ERR_FAIL);
        CHECK(GetLastError() == ERROR_ACCESS_DENIED);
        CHECK(!pending && !handles && !bad_io && !p.writing && !p.wait_running);
        CHECK(completions == 2);
    }
    cancel_error = ERROR_SUCCESS;

    /* Output discard must settle the pending write before clearing the queue,
       without disrupting the receive wait. Input-only discard leaves it alone. */
    {
        struct sp_port p = { .name = "COM1", .hdl = INVALID_HANDLE_VALUE };
        fail_step = steps = completions = canceled = purged = 0;
        CHECK(sp_open(&p, SP_MODE_READ_WRITE) == SP_OK);
        p.writing = TRUE;
        pending |= 1 << p.write_ovl.hEvent;
        CHECK(sp_flush(&p, SP_BUF_INPUT) == SP_OK);
        CHECK(p.writing && p.wait_running && completions == 0 && canceled == 0);
        CHECK(purged == PURGE_RXCLEAR);
        purged = 0;
        CHECK(sp_flush(&p, SP_BUF_OUTPUT) == SP_OK);
        CHECK(!p.writing && p.wait_running && completions == 1);
        CHECK(pending == (1 << p.wait_ovl.hEvent));
        CHECK(purged == PURGE_TXCLEAR);
        CHECK(canceled == (1 << p.write_ovl.hEvent));

        p.writing = TRUE;
        pending |= 1 << p.write_ovl.hEvent;
        cancel_error = ERROR_ACCESS_DENIED;
        purged = 0;
        CHECK(sp_flush(&p, SP_BUF_OUTPUT) == SP_ERR_FAIL);
        CHECK(GetLastError() == ERROR_ACCESS_DENIED);
        CHECK(!p.writing && p.wait_running && completions == 2 && purged == 0);
        CHECK(pending == (1 << p.wait_ovl.hEvent));
        cancel_error = ERROR_SUCCESS;

        p.writing = TRUE;
        pending |= 1 << p.write_ovl.hEvent;
        /* A deferred read failure must precede cancellation and purge. */
        p.deferred_read_error = ERROR_ACCESS_DENIED;
        canceled = 0;
        CHECK(sp_flush(&p, SP_BUF_BOTH) == SP_ERR_FAIL);
        CHECK(GetLastError() == ERROR_ACCESS_DENIED && !p.deferred_read_error);
        CHECK(p.writing && p.wait_running && !canceled && !purged && completions == 2);
        CHECK(pending == ((1 << p.write_ovl.hEvent) | (1 << p.wait_ovl.hEvent)));
        CHECK(sp_flush(&p, SP_BUF_BOTH) == SP_OK);
        CHECK(!p.writing && p.wait_running && completions == 3);
        CHECK(purged == (PURGE_TXCLEAR | PURGE_RXCLEAR));
        CHECK(sp_close(&p) == SP_OK);
        CHECK(!pending && !handles && !bad_io);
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

run_probe(probe)
