/* Exercise patched libserialport with real Win32 overlapped operations.
 * A local named pipe supplies cancellable I/O and real event handles.
 * It cannot emulate serial-specific ioctls such as SetCommTimeouts. */
#include "libserialport_internal.h"
#include "check.h"

static HANDLE open_pipe(struct sp_port *port)
{
    char name[128];
    CHECK(snprintf(name, sizeof(name), "\\\\.\\pipe\\serialport-check-%lu",
                   (unsigned long)GetCurrentProcessId()) > 0);
    memset(port, 0, sizeof(*port));
    port->hdl = CreateNamedPipeA(name, PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
                                 PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
                                 1, 4096, 4096, 0, NULL);
    CHECK(port->hdl != INVALID_HANDLE_VALUE);
    HANDLE peer = CreateFileA(name, GENERIC_READ | GENERIC_WRITE, 0, NULL,
                              OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
    CHECK(peer != INVALID_HANDLE_VALUE);
    /* The peer connected before ConnectNamedPipe was called. */
    OVERLAPPED connect = {0};
    connect.hEvent = CreateEvent(NULL, TRUE, FALSE, NULL);
    CHECK(connect.hEvent != NULL);
    CHECK(!ConnectNamedPipe(port->hdl, &connect));
    CHECK(GetLastError() == ERROR_PIPE_CONNECTED);
    CHECK(CloseHandle(connect.hEvent));

    port->name = "native pipe";
    port->read_ovl.hEvent = CreateEvent(NULL, TRUE, TRUE, NULL);
    port->write_ovl.hEvent = CreateEvent(NULL, TRUE, TRUE, NULL);
    port->wait_ovl.hEvent = CreateEvent(NULL, TRUE, TRUE, NULL);
    CHECK(port->read_ovl.hEvent && port->write_ovl.hEvent && port->wait_ovl.hEvent);
    InitializeSRWLock(&port->timeouts_lock);
    return peer;
}

static void start_pending_write(struct sp_port *port)
{
    /* No reader drains the peer. Exhaust its buffer quota if Windows can
     * accept an entire write immediately. Never submit while one is pending. */
    port->write_buf_size = 1024 * 1024;
    port->write_buf = calloc(port->write_buf_size, 1);
    CHECK(port->write_buf);
    for (unsigned int attempt = 0; attempt < 16; ++attempt) {
        if (!WriteFile(port->hdl, port->write_buf, port->write_buf_size,
                       NULL, &port->write_ovl)) {
            CHECK(GetLastError() == ERROR_IO_PENDING);
            CHECK(!HasOverlappedIoCompleted(&port->write_ovl));
            port->pending_write_size = port->write_buf_size;
            port->writing = TRUE;
            return;
        }
    }
    CHECK(port->writing); /* quota was not exhausted within the bounded writes */
}

static void start_pending_receive(struct sp_port *port)
{
    /* A pending read holds the same per-port storage/event that a background
     * WaitCommEvent uses on a real serial device. No data will arrive unless
     * we explicitly write to the peer. */
    CHECK(!ReadFile(port->hdl, &port->events, 1, NULL, &port->wait_ovl));
    CHECK(GetLastError() == ERROR_IO_PENDING);
    CHECK(!HasOverlappedIoCompleted(&port->wait_ovl));
    port->wait_running = TRUE;
}

static void check_close(void)
{
    struct sp_port port;
    HANDLE peer = open_pipe(&port);
    start_pending_receive(&port);
    start_pending_write(&port);

    struct sp_event_set *set;
    CHECK(sp_new_event_set(&set) == SP_OK);
    CHECK(sp_add_port_events(set, &port, SP_EVENT_RX_READY | SP_EVENT_TX_READY) == SP_OK);
    CHECK(set->count == 2);
    CHECK(sp_wait(set, 10) == SP_OK);

    OVERLAPPED peer_write = {0};
    DWORD transferred;
    peer_write.hEvent = CreateEvent(NULL, TRUE, FALSE, NULL);
    CHECK(peer_write.hEvent != NULL);
    const char byte = 'a';
    if (!WriteFile(peer, &byte, 1, NULL, &peer_write))
        CHECK(GetLastError() == ERROR_IO_PENDING);
    CHECK(GetOverlappedResult(peer, &peer_write, &transferred, TRUE));
    CHECK(transferred == 1);
    CHECK(CloseHandle(peer_write.hEvent));
    CHECK(sp_wait(set, 2000) == SP_OK);
    CHECK(GetOverlappedResult(port.hdl, &port.wait_ovl, &transferred, FALSE));
    CHECK(transferred == 1);
    port.wait_running = FALSE;
    start_pending_receive(&port);
    sp_free_event_set(set);

    CHECK(sp_close(&port) == SP_OK);
    CHECK(port.hdl == INVALID_HANDLE_VALUE);
    CHECK(!port.writing && !port.wait_running);
    CHECK(HasOverlappedIoCompleted(&port.write_ovl));
    CHECK(HasOverlappedIoCompleted(&port.wait_ovl));
    CHECK(port.read_ovl.hEvent == INVALID_HANDLE_VALUE);
    CHECK(port.write_ovl.hEvent == INVALID_HANDLE_VALUE);
    CHECK(port.wait_ovl.hEvent == INVALID_HANDLE_VALUE);
    CHECK(!port.write_buf && !port.write_buf_size);
    CHECK(CloseHandle(peer));
}

static void check_write_failure(void)
{
    struct sp_port port;
    HANDLE peer = open_pipe(&port);
    start_pending_write(&port);
    CHECK(CancelIoEx(port.hdl, &port.write_ovl));
    CHECK(WaitForSingleObject(port.write_ovl.hEvent, 5000) == WAIT_OBJECT_0);
    /* A later write must report the cancelled operation rather than reuse
     * its buffer and attempt a fresh write. */
    CHECK(sp_nonblocking_write(&port, "a", 1) == SP_ERR_FAIL);
    CHECK(sp_last_error_code() == ERROR_OPERATION_ABORTED);
    CHECK(!port.writing);
    CHECK(sp_close(&port) == SP_OK);
    CHECK(CloseHandle(peer));
}

int main(void)
{
    check_close();
    check_write_failure();
    return 0;
}
