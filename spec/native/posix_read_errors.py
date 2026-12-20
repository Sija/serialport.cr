"""Inject terminal-driver errors during POSIX reads.

Exercise the actual native read loops with controlled EIO and EAGAIN
results. A confirmed hangup must preserve progress without masking unrelated
errors, including when the hangup check itself is interrupted.
"""
from native_probe import extract, read_source, run_probe

source = read_source()
functions = extract(
    source, "#ifndef _WIN32\n/* With VMIN=VTIME=0", "SP_API enum sp_return sp_input_waiting("
)

probe = r"""
#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/time.h>
#include <unistd.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "Failed: %s\n", #test); exit(1); } } while (0)
#define SP_API
#define TRACE(...)
#define CHECK_OPEN_PORT()
#define DEBUG_FMT(...)
#define DEBUG(...)
#define RETURN_ERROR(err, msg) return (err)
#define RETURN_FAIL(msg) return SP_ERR_FAIL
#define RETURN_INT(count) return (count)

enum sp_return { SP_OK = 0, SP_ERR_ARG = -1, SP_ERR_FAIL = -2 };
struct sp_port { int fd; char *name; };
struct timeout { unsigned int ms; };
static void timeout_start(struct timeout *timeout, unsigned int ms) { timeout->ms = ms; }
static int timeout_check(struct timeout *timeout) { (void)timeout; return 0; }
static void timeout_update(struct timeout *timeout) { (void)timeout; }
static struct timeval *timeout_timeval(struct timeout *timeout) { (void)timeout; return NULL; }

static int partial, read_error, hangup, reads;
static ssize_t mock_read(int fd, void *buf, size_t count) {
    (void)fd;
    CHECK(++reads <= 2);
    if (reads == 1 && partial) {
        CHECK(count >= 2);
        memcpy(buf, "ab", 2);
        return 2;
    }
    errno = read_error;
    return -1;
}

static int mock_select(int nfds, fd_set *r, fd_set *w, fd_set *e, struct timeval *t) {
    (void)nfds; (void)r; (void)w; (void)e; (void)t;
    return 1;
}

static int mock_poll(struct pollfd *fds, nfds_t nfds, int timeout) {
    CHECK(nfds == 1 && timeout == 0);
    if (hangup < 0) {
        errno = EINTR;
        return -1;
    }
    fds[0].revents = hangup ? POLLHUP : 0;
    return hangup;
}

#define read mock_read
#define select mock_select
#define poll mock_poll
""" + functions + r"""

int main(void) {
    struct sp_port port = {.fd = 3, .name = "tty"};
    unsigned char buffer[4] = {0};

    for (int i = 0; i < 2; ++i) {
        read_error = i ? EAGAIN : EIO;
        hangup = partial = 1;
        reads = 0;
        CHECK(sp_blocking_read(&port, buffer, sizeof(buffer), 0) == 2);
        CHECK(memcmp(buffer, "ab", 2) == 0 && reads == 2);

        partial = reads = 0;
        CHECK(sp_blocking_read(&port, buffer, sizeof(buffer), 0) == SP_ERR_FAIL);
        CHECK(errno == EIO);
        reads = 0;
        CHECK(sp_blocking_read_next(&port, buffer, sizeof(buffer), 0) == SP_ERR_FAIL);
        CHECK(errno == EIO);
        reads = 0;
        CHECK(sp_nonblocking_read(&port, buffer, sizeof(buffer)) == SP_ERR_FAIL);
        CHECK(errno == EIO);
    }

    /* Unrelated EIO must propagate rather than return partial success. An
       interrupted hangup check must not overwrite the original error. */
    read_error = EIO;
    partial = 1;
    for (hangup = -1; hangup <= 0; ++hangup) {
        reads = 0;
        CHECK(sp_blocking_read(&port, buffer, sizeof(buffer), 0) == SP_ERR_FAIL);
        CHECK(errno == EIO);
    }

    return 0;
}
"""

run_probe(probe)
