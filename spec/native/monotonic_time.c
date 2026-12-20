/* Exercise the 0.1.1 POSIX timeout loops without sleeping or changing
 * the system clock. Simulate an interrupt just before the deadline. */
#include "config.h"
#include "libserialport.h"
#include "libserialport_internal.h"
#include "check.h"
#include <time.h>

static int samples, waits, fail_at;

static int sample_time(clockid_t clock, struct timespec *now)
{
    CHECK(clock == CLOCK_MONOTONIC);
    if (++samples == fail_at) {
        errno = EIO;
        return -1;
    }
    CHECK(samples <= 2);
    now->tv_sec = 10;
    now->tv_nsec = samples == 1 ? 0 : 9750000;
    return 0;
}

static int interrupt_once(void)
{
    CHECK(++waits <= 2);
    if (waits == 1) {
        errno = EINTR;
        return -1;
    }
    return 0;
}

static int test_select(int count, fd_set *in, fd_set *out, fd_set *err,
                       struct timeval *timeout)
{
    CHECK(timeout && timeout->tv_sec == 0);
    CHECK(timeout->tv_usec == (waits ? 250 : 10000));
    return interrupt_once();
}

static int test_poll(struct pollfd *fds, nfds_t count, int ms)
{
    CHECK(ms == (waits ? 1 : 10));
    return interrupt_once();
}

#define clock_gettime sample_time
#define select test_select
#define poll test_poll
#include "serialport.c"

int main(void)
{
    struct sp_port port = {.name = "test", .fd = 1};
    enum sp_event mask = SP_EVENT_RX_READY;
    struct sp_event_set set = {.handles = &port.fd, .masks = &mask, .count = 1};
    char byte = 0;
    for (fail_at = 0; fail_at <= 2; ++fail_at) {
        for (int op = 0; op < 4; ++op) {
            samples = waits = 0;
            int rc;
            switch (op) {
            case 0: rc = sp_blocking_read(&port, &byte, 1, 10); break;
            case 1: rc = sp_blocking_read_next(&port, &byte, 1, 10); break;
            case 2: rc = sp_blocking_write(&port, &byte, 1, 10); break;
            default: rc = sp_wait(&set, 10); break;
            }
            if (fail_at) {
                CHECK(rc == SP_ERR_FAIL && errno == EIO);
                CHECK(samples == fail_at && waits == fail_at - 1);
            } else {
                CHECK(rc == 0 && samples == 2 && waits == 2);
            }
        }
    }
    return 0;
}
