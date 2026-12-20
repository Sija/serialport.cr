/* Exercise native reads with real descriptors, without requiring
 * serial hardware or opening a terminal which lacks modem-control ioctls. */
#ifdef __linux__
#define _XOPEN_SOURCE 600
#endif
#include "config.h"
#include "libserialport.h"
#include "libserialport_internal.h"
#include "check.h"

#include <signal.h>

typedef enum sp_return (*read_fn)(struct sp_port *, void *, size_t, unsigned int);

static void check_disconnected(int fd)
{
    struct sp_port port = {.name = "disconnected", .fd = fd};
    unsigned char buffer[4];

    CHECK(sp_nonblocking_read(&port, buffer, sizeof(buffer)) == SP_ERR_FAIL);
    CHECK(errno == EIO);
    CHECK(sp_last_error_code() == EIO);
    CHECK(sp_nonblocking_read(&port, buffer, 0) == 0);

    read_fn reads[] = {sp_blocking_read, sp_blocking_read_next};
    unsigned int timeouts[] = {100, 0};

    for (size_t i = 0; i < ARRAY_SIZE(reads); ++i) {
        for (size_t j = 0; j < ARRAY_SIZE(timeouts); ++j) {
            CHECK(reads[i](&port, buffer, sizeof(buffer), timeouts[j]) == SP_ERR_FAIL);
            CHECK(sp_last_error_code() == EIO);
        }
    }
}

static void check_pipe(void)
{
    int fds[2];
    CHECK(pipe(fds) == 0);
    CHECK(close(fds[1]) == 0);
    check_disconnected(fds[0]);
    CHECK(close(fds[0]) == 0);
}

static unsigned int debug_calls;

static void clobber_errno(const char *format, ...)
{
    (void)format;
    ++debug_calls;
    errno = ENOENT;
}

static void check_debug_error(void)
{
    sp_set_debug_handler(clobber_errno);
    check_pipe();
    CHECK(debug_calls > 0);
    sp_set_debug_handler(NULL);
}

static void check_partial(void)
{
    int fds[2];
    CHECK(pipe(fds) == 0);
    CHECK(write(fds[1], "ab", 2) == 2);
    CHECK(close(fds[1]) == 0);
    struct sp_port port = {.name = "partial", .fd = fds[0]};
    unsigned char buffer[4] = {0};

    CHECK(sp_blocking_read(&port, buffer, sizeof(buffer), 0) == 2);
    CHECK(memcmp(buffer, "ab", 2) == 0);
    check_disconnected(fds[0]);
    CHECK(close(fds[0]) == 0);
}

static void check_nonblocking_partial(void)
{
    int fds[2];
    CHECK(pipe(fds) == 0);
    CHECK(fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0);
    struct sp_port port = {.name = "nonblocking partial", .fd = fds[0]};
    unsigned char buffer[4] = {0};

    CHECK(sp_nonblocking_read(&port, buffer, sizeof(buffer)) == 0);
    CHECK(write(fds[1], "ab", 2) == 2);
    CHECK(close(fds[1]) == 0);
    CHECK(sp_nonblocking_read(&port, buffer, sizeof(buffer)) == 2);
    CHECK(memcmp(buffer, "ab", 2) == 0);
    check_disconnected(fds[0]);
    CHECK(close(fds[0]) == 0);
}

static void check_pty(void)
{
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    CHECK(master >= 0);
    CHECK(grantpt(master) == 0);
    CHECK(unlockpt(master) == 0);
    const char *name = ptsname(master);
    CHECK(name != NULL);
    int slave = open(name, O_RDWR | O_NOCTTY | O_NONBLOCK);
    CHECK(slave >= 0);

    /* A connected, idle terminal configured with VMIN=VTIME=0 must not
     * be mistaken for a hung-up terminal. */
    struct termios term;
    CHECK(tcgetattr(slave, &term) == 0);
    term.c_lflag &= ~ICANON;
    term.c_cc[VMIN] = 0;
    term.c_cc[VTIME] = 0;
    CHECK(tcsetattr(slave, TCSANOW, &term) == 0);
    struct sp_port port = {.name = "idle terminal", .fd = slave};
    unsigned char byte;
    CHECK(sp_nonblocking_read(&port, &byte, 1) == 0);
    CHECK(sp_blocking_read(&port, &byte, 1, 10) == 0);
    CHECK(sp_blocking_read_next(&port, &byte, 1, 10) == 0);

    CHECK(close(master) == 0);
    check_disconnected(slave);
    CHECK(close(slave) == 0);
}

int main(void)
{
    /* Ensure regressions to an indefinite busy loop cannot hang CI. */
    signal(SIGALRM, SIG_DFL);
    alarm(3);
    check_pipe();
    check_debug_error();
    check_partial();
    check_nonblocking_partial();
    check_pty();
    alarm(0);
    return 0;
}
