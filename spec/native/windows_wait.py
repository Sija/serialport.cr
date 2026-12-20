"""Exercise Windows receive event rearming after empty reads and queue checks."""

from native_probe import extract, read_source, run_probe

source = read_source()
functions = extract(source, "static enum sp_return restart_wait(", "#endif")
functions += extract(source, "static enum sp_return check_read_error(", "#endif")
functions += extract(source, "static enum sp_return restart_wait_if_needed(", "/* Always retrieve the transferred byte count")
functions += extract(source, "SP_API enum sp_return sp_flush(", "\n}\n") + "\n}\n"
functions += extract(source, "SP_API enum sp_return sp_input_waiting(", "SP_API enum sp_return sp_output_waiting(")

probe = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdbool.h>

#define _WIN32
#define SP_API
#define TRACE(...)
#define CHECK_OPEN_PORT()
#define DEBUG_FMT(...)
#define RETURN_ERROR(code, msg) return (code)
#define PURGE_RXCLEAR 1
#define PURGE_TXCLEAR 2
#define RETURN_INT(count) return (count)
#define TRUE 1
#define FALSE 0
#define ERROR_SUCCESS 0
#define ERROR_IO_PENDING 997
#define ERROR_IO_INCOMPLETE 996
#define ERROR_OPERATION_ABORTED 995
#define ERROR_ACCESS_DENIED 5
#define CHECK(test) do { if (!(test)) { fprintf(stderr, "Failed: %s\n", #test); exit(1); } } while (0)
#define DEBUG(...)
#define RETURN_OK() return SP_OK
#define RETURN_FAIL(msg) return SP_ERR_FAIL
#define TRY(expr) do { enum sp_return rc = (expr); if (rc < 0) return rc; } while (0)

typedef uint32_t DWORD;
typedef int HANDLE;
typedef struct { int completed; HANDLE hEvent; } OVERLAPPED;
typedef struct { DWORD cbInQue; } COMSTAT;
enum sp_return { SP_OK = 0, SP_ERR_ARG = -1, SP_ERR_FAIL = -2 };
enum sp_buffer { SP_BUF_INPUT = 1, SP_BUF_OUTPUT = 2, SP_BUF_BOTH = 3 };
struct sp_port {
    HANDLE hdl;
    OVERLAPPED wait_ovl, write_ovl;
    int writing;
    DWORD events, deferred_read_error;
    int wait_running;
};

static struct sp_port port;
static DWORD error_code, completion_error, queued;
static int start_fails, signals;
static int queries, rearms, harvested, clear_fails, immediate, arrival;
static void SetLastError(DWORD error) { error_code = error; }
static DWORD GetLastError(void) { return error_code; }
#define HasOverlappedIoCompleted(ovl) ((ovl)->completed)

static int GetOverlappedResult(HANDLE h, OVERLAPPED *ovl, DWORD *size, int wait) {
    (void)h;
    CHECK(!wait);
    ++harvested;
    if (!ovl->completed) {
        error_code = ERROR_IO_INCOMPLETE;
        return FALSE;
    }
    if (completion_error) {
        error_code = completion_error;
        return FALSE;
    }
    *size = 1;
    return TRUE;
}

static int ClearCommError(HANDLE h, DWORD *errors, COMSTAT *status) {
    (void)h;
    ++queries;
    if (clear_fails) {
        error_code = ERROR_ACCESS_DENIED;
        return FALSE;
    }
    *errors = 0;
    status->cbInQue = queued;
    if (arrival) {
        queued = 1;
        port.wait_ovl.completed = 1;
        arrival = 0;
    }
    return TRUE;
}

static enum sp_return cancel_pending_io(struct sp_port *p, OVERLAPPED *ovl) {
    abort(); /* No output is pending in these receive tests. */
}

static int PurgeComm(HANDLE h, DWORD flags) {
    (void)h;
    if (flags & PURGE_RXCLEAR) {
        queued = 0;
        if (arrival) {
            /* The purge has finished, but sp_flush has not returned yet. */
            queued = 1;
            port.wait_ovl.completed = 1;
            arrival = 0;
        }
    }
    return TRUE;
}

static int SetEvent(HANDLE event) {
    CHECK(event == 42);
    ++signals;
    SetLastError(0);
    return TRUE;
}

static int WaitCommEvent(HANDLE h, DWORD *events, OVERLAPPED *ovl) {
    (void)h; (void)events;
    ++rearms;
    if (immediate) {
        --immediate;
        ovl->completed = 1;
        return TRUE;
    }
    ovl->completed = 0;
    error_code = start_fails ? ERROR_ACCESS_DENIED : ERROR_IO_PENDING;
    return FALSE;
}

""" + functions + r"""

static void reset(int running, int completed) {
    port = (struct sp_port){ .wait_running = running, .wait_ovl = { completed, 42 } };
    start_fails = signals = 0;
    queued = completion_error = queries = rearms = harvested = clear_fails = immediate = arrival = 0;
}

int main(void) {
    /* A failed submission leaves no request to wake the next waiter. */
    reset(1, 1);
    start_fails = 1;
    CHECK(finish_read(&port, 1) == SP_OK);
    CHECK(signals == 1 && !port.wait_running);
    start_fails = 0;
    CHECK(sp_input_waiting(&port) == SP_ERR_FAIL);
    CHECK(GetLastError() == ERROR_ACCESS_DENIED);
    CHECK(sp_input_waiting(&port) == 0 && port.wait_running && signals == 1);

    /* A maintenance error after progress is reported before the next
       input operation, even if it is a queue snapshot or discard. */
    reset(1, 1);
    completion_error = ERROR_ACCESS_DENIED;
    CHECK(finish_read(&port, 1) == SP_OK);
    CHECK(!port.wait_running && harvested == 1 && queries == 1);
    SetLastError(0);
    CHECK(sp_input_waiting(&port) == SP_ERR_FAIL);
    CHECK(GetLastError() == ERROR_ACCESS_DENIED && queries == 1);
    CHECK(sp_input_waiting(&port) == 0 && rearms == 1 && harvested == 1);

    reset(1, 1);
    clear_fails = 1;
    CHECK(finish_read(&port, 1) == SP_OK);
    clear_fails = 0;
    queued = 1;
    CHECK(sp_flush(&port, SP_BUF_OUTPUT) == SP_OK);
    CHECK(sp_flush(&port, SP_BUF_INPUT) == SP_ERR_FAIL);
    CHECK(GetLastError() == ERROR_ACCESS_DENIED && queued == 1);
    CHECK(sp_flush(&port, SP_BUF_INPUT) == SP_OK && queued == 0 && rearms == 1);

    /* Truly pending wait: empty read leaves it pending without querying. */
    reset(1, 0);
    CHECK(restart_wait_if_needed(&port) == SP_OK);
    CHECK(!queries && !harvested && !rearms && port.wait_running);

    /* Completed wait with no queued bytes (e.g. EV_ERR): rearm once. */
    reset(1, 1);
    CHECK(restart_wait_if_needed(&port) == SP_OK);
    CHECK(queries == 1 && harvested == 1 && rearms == 1 && !port.wait_ovl.completed);
    CHECK(restart_wait_if_needed(&port) == SP_OK);
    CHECK(queries == 1 && rearms == 1);

    /* WaitCommEvent itself may have completed immediately. */
    reset(0, 0);
    immediate = 1;
    CHECK(restart_wait(&port) == SP_OK);
    CHECK(!port.wait_running && port.wait_ovl.completed && rearms == 1);
    CHECK(restart_wait_if_needed(&port) == SP_OK);
    CHECK(queries == 1 && !harvested && rearms == 2);
    CHECK(port.wait_running && !port.wait_ovl.completed);

    /* An aborted wait is harvested by restart_wait, then rearmed. */
    reset(1, 1);
    completion_error = ERROR_OPERATION_ABORTED;
    CHECK(restart_wait_if_needed(&port) == SP_OK);
    CHECK(port.wait_running && rearms == 1);
    CHECK(restart_wait_if_needed(&port) == SP_OK);
    CHECK(queries == 1 && harvested == 1 && rearms == 1 && port.wait_running);

    /* A replacement wait may itself complete synchronously. An empty
       read must rearm that wakeup without harvesting the abort twice. */
    reset(1, 1);
    completion_error = ERROR_OPERATION_ABORTED;
    immediate = 1;
    CHECK(restart_wait_if_needed(&port) == SP_OK);
    CHECK(!port.wait_running && harvested == 1 && rearms == 1);
    CHECK(restart_wait_if_needed(&port) == SP_OK);
    CHECK(port.wait_running && harvested == 1 && rearms == 2);

    /* Keep a completed wakeup signaled while unread input remains. */
    reset(1, 1);
    queued = 1;
    CHECK(restart_wait_if_needed(&port) == SP_OK);
    CHECK(queries == 1 && !harvested && !rearms && port.wait_ovl.completed);
    queued = 0;
    CHECK(restart_wait_if_needed(&port) == SP_OK);
    CHECK(queries == 2 && rearms == 1);

    reset(1, 1);
    clear_fails = 1;
    CHECK(restart_wait_if_needed(&port) == SP_ERR_FAIL);
    CHECK(GetLastError() == ERROR_ACCESS_DENIED && !rearms);

    /* An empty queue snapshot must also rearm a completed wait, without
       querying the driver more than once. */
    reset(1, 1);
    CHECK(sp_input_waiting(&port) == 0);
    CHECK(queries == 1 && harvested == 1 && rearms == 1 && !port.wait_ovl.completed);
    CHECK(sp_input_waiting(&port) == 0);
    CHECK(queries == 2 && harvested == 1 && rearms == 1 && port.wait_running);

    reset(0, 0);
    immediate = 1;
    CHECK(restart_wait(&port) == SP_OK);
    CHECK(!port.wait_running && port.wait_ovl.completed && rearms == 1);
    CHECK(sp_input_waiting(&port) == 0);
    CHECK(queries == 1 && !harvested && rearms == 2 && port.wait_running);

    /* A receive completion after an empty snapshot belongs to newly
       arriving input, not to the observed empty queue. */
    reset(1, 0);
    arrival = 1;
    CHECK(sp_input_waiting(&port) == 0);
    CHECK(queries == 1 && !harvested && !rearms && port.wait_ovl.completed);
    CHECK(sp_input_waiting(&port) == 1);
    CHECK(queries == 2 && !harvested && !rearms && port.wait_ovl.completed);

    /* A pending wait cannot be rearmed. Querying the driver here could
       defer a failure without a signaled event to wake the next waiter. */
    reset(1, 0);
    clear_fails = 1;
    CHECK(finish_read(&port, 1) == SP_OK);
    CHECK(!queries && !harvested && !rearms && !signals);
    CHECK(!port.deferred_read_error && port.wait_running && !port.wait_ovl.completed);
    clear_fails = 0;
    port.wait_ovl.completed = 1;
    queued = 1;
    CHECK(sp_input_waiting(&port) == 1 && !harvested);

    for (int mask = SP_BUF_INPUT; mask <= SP_BUF_BOTH; mask += 2) {
        reset(1, 0);
        arrival = 1;
        CHECK(sp_flush(&port, mask) == SP_OK);
        CHECK(queued == 1 && !harvested && !rearms && port.wait_ovl.completed);

        reset(1, 1);
        queued = 1;
        CHECK(sp_flush(&port, mask) == SP_OK);
        CHECK(!queued && harvested == 1 && rearms == 1 && port.wait_running);
    }

    reset(1, 1);
    CHECK(sp_flush(&port, SP_BUF_OUTPUT) == SP_OK);
    CHECK(!harvested && !rearms && port.wait_ovl.completed);

    /* A nonempty queue snapshot must preserve the signaled wait. */
    reset(1, 1);
    queued = 2;
    CHECK(sp_input_waiting(&port) == 2);
    CHECK(queries == 1 && !harvested && !rearms && port.wait_ovl.completed);

    /* An aborted wait is rearmed after a zero count, too. */
    reset(1, 1);
    completion_error = ERROR_OPERATION_ABORTED;
    CHECK(sp_input_waiting(&port) == 0);
    CHECK(queries == 1 && harvested == 1 && rearms == 1 && port.wait_running);
    CHECK(sp_input_waiting(&port) == 0);
    CHECK(queries == 2 && harvested == 1 && rearms == 1 && port.wait_running);

    reset(1, 1);
    completion_error = ERROR_ACCESS_DENIED;
    CHECK(sp_input_waiting(&port) == SP_ERR_FAIL);
    CHECK(GetLastError() == ERROR_ACCESS_DENIED && harvested == 1 && !rearms);

    /* A terminal failure must only be harvested once. */
    CHECK(!port.wait_running);
    CHECK(sp_input_waiting(&port) == 0);
    CHECK(harvested == 1 && rearms == 1 && port.wait_running);

    reset(1, 1);
    clear_fails = 1;
    CHECK(sp_input_waiting(&port) == SP_ERR_FAIL);
    CHECK(GetLastError() == ERROR_ACCESS_DENIED && !rearms);

    return 0;
}
"""

run_probe(probe)
