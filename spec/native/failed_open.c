/* Compile against a configured libserialport source tree. No serial device
 * is needed: the lock must fail before sp_open queries the terminal. */
#include "libserialport_internal.h"
#include "check.h"

int main(void)
{
    char path[] = "/tmp/serialport-lock-XXXXXX";
    int owner = mkstemp(path);
    CHECK(owner >= 0);
    CHECK(flock(owner, LOCK_EX | LOCK_NB) == 0);

    int next_fd = dup(owner);
    CHECK(next_fd >= 0);
    close(next_fd);
    struct sp_port port = {.name = path, .fd = -1};
    for (int i = 0; i < 3; i++) {
        CHECK(sp_open(&port, SP_MODE_READ_WRITE) == SP_ERR_FAIL);
        CHECK(errno == EWOULDBLOCK);
        CHECK(port.fd == -1);
        CHECK(dup(owner) == next_fd);
        close(next_fd);
    }
    close(owner);
    unlink(path);
    return 0;
}
