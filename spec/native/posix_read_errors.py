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
if "monotonic_time(" in functions:
    functions = extract(source, "static int monotonic_time(", "#endif") + functions

probe = r"""
#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/time.h>
#include <time.h>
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
static int final_data, final_error;
static int real_pipe, peer = -1;
static ssize_t mock_read(int fd, void *buf, size_t count) {
    if (real_pipe)
        return read(fd, buf, count);
    (void)fd;
    CHECK(++reads <= (partial && final_data ? 3 : 2));
    if (reads == (partial ? 3 : 2) && final_data) {
        CHECK(count >= 2);
        memcpy(buf, "cd", 2);
        return 2;
    }
    if (reads == 2 && final_error) {
        errno = final_error;
        return -1;
    }
    if (reads == 1 && partial) {
        CHECK(count >= 2);
        memcpy(buf, "ab", 2);
        return 2;
    }
    errno = read_error;
    return read_error ? -1 : 0;
}

static int mock_select(int nfds, fd_set *r, fd_set *w, fd_set *e, struct timeval *t) {
    (void)nfds; (void)r; (void)w; (void)e; (void)t;
    return 1;
}

static int mock_poll(struct pollfd *fds, nfds_t nfds, int timeout) {
    CHECK(nfds == 1 && timeout == 0);
    if (real_pipe) {
        if (peer >= 0) {
            /* Queue data and disconnect after the first real read. */
            CHECK(write(peer, "ef", 2) == 2);
            CHECK(close(peer) == 0);
            peer = -1;
        }
        return poll(fds, nfds, timeout);
    }
    if (hangup < 0) {
        errno = EINTR;
        return -1;
    }
    fds[0].revents = hangup;
    return hangup;
}

#define read mock_read
#define select mock_select
#define poll mock_poll
""" + functions + r"""

static enum sp_return nonblocking_read(struct sp_port *port, void *buf, size_t count,
                                      unsigned int timeout_ms) {
    (void)timeout_ms;
    return sp_nonblocking_read(port, buf, count);
}

int main(void) {
    struct sp_port port = {.fd = 3, .name = "tty"};
    unsigned char buffer[4] = {0};

    for (int i = 0; i < 2; ++i) {
        read_error = i ? EAGAIN : EIO;
        hangup = POLLHUP;
        partial = 1;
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

        /* The callers not requesting hangup classification still propagate
           the original error, including after an interrupted poll. */
        partial = reads = 0;
        CHECK(sp_blocking_read_next(&port, buffer, sizeof(buffer), 0) == SP_ERR_FAIL);
        CHECK(errno == EIO && reads == 1);
        reads = 0;
        CHECK(sp_nonblocking_read(&port, buffer, sizeof(buffer)) == SP_ERR_FAIL);
        CHECK(errno == EIO && reads == 1);
        partial = 1;
    }

    /* Data arriving after an unsuccessful read but before the hangup
       check must still be delivered. A readable hangup merits at most
       one final read; an empty retry must not turn into a busy loop. */
    typedef enum sp_return (*read_fn)(struct sp_port *, void *, size_t, unsigned int);
    read_fn read_fns[] = {sp_blocking_read, sp_blocking_read_next, nonblocking_read};
    partial = 0;
    hangup = POLLHUP | POLLIN;
    int errors[] = {0, EAGAIN, EIO};
    for (size_t i = 0; i < sizeof(read_fns) / sizeof(*read_fns); ++i) {
        for (size_t j = 0; j < sizeof(errors) / sizeof(*errors); ++j) {
            read_error = errors[j];
            final_data = 1;
            reads = 0;
            CHECK(read_fns[i](&port, buffer, 2, 0) == 2);
            CHECK(memcmp(buffer, "cd", 2) == 0 && reads == 2);

            final_data = reads = 0;
            CHECK(read_fns[i](&port, buffer, 2, 0) == SP_ERR_FAIL);
            CHECK(errno == EIO && reads == 2);

            final_error = EBADF;
            reads = 0;
            CHECK(read_fns[i](&port, buffer, 2, 0) == SP_ERR_FAIL);
            CHECK(errno == EBADF && reads == 2);
            final_error = 0;
        }
    }

    partial = final_data = 1;
    reads = 0;
    CHECK(sp_blocking_read(&port, buffer, sizeof(buffer), 0) == 4);
    CHECK(memcmp(buffer, "abcd", 4) == 0 && reads == 3);
    partial = final_data = 0;

    /* Ordinary POLLIN isn't a hangup; nonblocking reads need not
       recheck the descriptor or repeatedly retry if input arrives. */
    read_error = EAGAIN;
    hangup = POLLIN;
    reads = 0;
    CHECK(sp_nonblocking_read(&port, buffer, sizeof(buffer)) == 0 && reads == 1);

    int fds[2];
    CHECK(pipe(fds) == 0);
    CHECK(fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0);
    port.fd = fds[0];
    real_pipe = 1;
    peer = fds[1];
    CHECK(sp_nonblocking_read(&port, buffer, sizeof(buffer)) == 2);
    CHECK(memcmp(buffer, "ef", 2) == 0 && peer == -1);
    CHECK(sp_nonblocking_read(&port, buffer, sizeof(buffer)) == SP_ERR_FAIL);
    CHECK(errno == EIO);
    CHECK(close(fds[0]) == 0);

    return 0;
}
"""

run_probe(probe)
