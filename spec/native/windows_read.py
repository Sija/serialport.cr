"""Inject immediate, delayed and canceled overlapped read completions.

All three native read bodies are compiled with a mock Windows API.
A pending operation retains the destination until completion, mirroring
the overlapped ReadFile ownership contract.
"""
from native_probe import extract, read_source, run_probe

source = read_source()
functions = extract(source, "static enum sp_return set_io_timeouts(", "static enum sp_return await_write_completion(")
if "static enum sp_return read_with_completion(" in source:
    functions += extract(source, "static enum sp_return read_with_completion(", "#endif")
functions += extract(source, "SP_API enum sp_return sp_blocking_read(", "SP_API enum sp_return sp_input_waiting(")

probe = r"""
#include <stdbool.h>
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
#define RETURN_OK() return SP_OK
#define RETURN_INT(count) return (count)
#define TRY(expr) do { enum sp_return rc = (expr); if (rc < 0) return rc; } while (0)

typedef uint32_t DWORD;
typedef int HANDLE;
typedef int SRWLOCK;
typedef struct { DWORD ReadIntervalTimeout, ReadTotalTimeoutMultiplier, ReadTotalTimeoutConstant;
                 DWORD WriteTotalTimeoutMultiplier, WriteTotalTimeoutConstant; } COMMTIMEOUTS;
typedef struct { int unused; } OVERLAPPED;
enum sp_return { SP_OK = 0, SP_ERR_ARG = -1, SP_ERR_FAIL = -2 };
struct sp_port { HANDLE hdl; COMMTIMEOUTS timeouts; SRWLOCK timeouts_lock; OVERLAPPED read_ovl; char *name; };

enum scenario { IMMEDIATE, PENDING, IMMEDIATE_EMPTY, PENDING_EMPTY, CANCELED, FAILED };
static enum scenario mode;
static unsigned char *destination;
static DWORD error_code, received;
static int restarted;
static DWORD GetLastError(void) { return error_code; }

static COMMTIMEOUTS expected;
static int submissions, retry_once;
static void SetLastError(DWORD error) { error_code = error; }
static void AcquireSRWLockExclusive(SRWLOCK *lock) { CHECK(!*lock); *lock = 1; }
static void ReleaseSRWLockExclusive(SRWLOCK *lock) { CHECK(*lock); *lock = 0; }

static int SetCommTimeouts(HANDLE h, COMMTIMEOUTS *settings) {
    (void)h;
    CHECK(settings->ReadIntervalTimeout == expected.ReadIntervalTimeout);
    CHECK(settings->ReadTotalTimeoutMultiplier == expected.ReadTotalTimeoutMultiplier);
    CHECK(settings->ReadTotalTimeoutConstant == expected.ReadTotalTimeoutConstant);
    return TRUE;
}

static int ReadFile(HANDLE h, void *buf, DWORD count, DWORD *bytes, OVERLAPPED *ovl) {
    (void)h; (void)bytes; (void)ovl;
    CHECK(count > 0 && !destination);
    CHECK(++submissions <= (retry_once ? 2 : 1));
    if (mode == FAILED) {
        error_code = ERROR_ACCESS_DENIED;
        return FALSE;
    }
    received = 0;
    if (mode == IMMEDIATE_EMPTY && (!retry_once || submissions == 1)) {
        if (bytes) *bytes = 0;
        return TRUE;
    }
    if (mode == IMMEDIATE || mode == IMMEDIATE_EMPTY) {
        *(unsigned char *)buf = 42;
        received = 1;
        if (bytes) *bytes = received;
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
        if (mode == PENDING || (mode == PENDING_EMPTY && retry_once && submissions == 2)) {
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

""" + functions + r"""

int main(void) {
    enum operation { FULL, NEXT, NONBLOCK };
    for (enum operation op = FULL; op <= NONBLOCK; ++op) {
        expected = (COMMTIMEOUTS){0, 0, 42, 0, 0};
        if (op == NEXT) expected = (COMMTIMEOUTS){MAXDWORD, MAXDWORD, 42, 0, 0};
        if (op == NONBLOCK) expected = (COMMTIMEOUTS){MAXDWORD, 0, 0, 0, 0};
        for (mode = IMMEDIATE; mode <= FAILED; ++mode) {
            struct sp_port port = {.name = "COM1"};
            unsigned char buffer[4] = {0};
            restarted = submissions = 0;
            enum sp_return rc;
            if (op == FULL) rc = sp_blocking_read(&port, buffer, sizeof(buffer), 42);
            else if (op == NEXT) rc = sp_blocking_read_next(&port, buffer, sizeof(buffer), 42);
            else rc = sp_nonblocking_read(&port, buffer, sizeof(buffer));
            CHECK(!destination);
            switch (mode) {
            case IMMEDIATE:
            case PENDING:
                CHECK(rc == 1 && buffer[0] == 42 && buffer[1] == 0 && restarted == 1);
                break;
            case IMMEDIATE_EMPTY:
            case PENDING_EMPTY:
                CHECK(rc == 0 && buffer[0] == 0 && restarted == 1);
                break;
            case CANCELED:
                CHECK(rc == SP_ERR_FAIL && GetLastError() == ERROR_OPERATION_ABORTED && !restarted);
                break;
            case FAILED:
                CHECK(rc == SP_ERR_FAIL && GetLastError() == ERROR_ACCESS_DENIED && !restarted);
                break;
            }
        }
    }

    /* The indefinite read-next mode must retry empty completions. */
    expected = (COMMTIMEOUTS){MAXDWORD, MAXDWORD, MAXDWORD - 1, 0, 0};
    retry_once = 1;
    for (mode = IMMEDIATE_EMPTY; mode <= PENDING_EMPTY; ++mode) {
        struct sp_port port = {.name = "COM1"};
        unsigned char buffer[4] = {0};
        restarted = submissions = 0;
        CHECK(sp_blocking_read_next(&port, buffer, sizeof(buffer), 0) == 1);
        CHECK(!destination && buffer[0] == 42 && restarted == 1 && submissions == 2);
    }
    return 0;
}
"""

run_probe(probe)
