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

static const BYTE payload[1024 * 1024] = {0, 42};

static size_t start_pending_write(struct sp_port *port)
{
    /* No reader drains the peer. Exhaust its buffer quota if Windows can
     * accept an entire write immediately. Never submit while one is pending. */
    port->write_buf_size = sizeof(payload);
    port->write_buf = malloc(port->write_buf_size);
    CHECK(port->write_buf);
    memset(port->write_buf, 0xff, port->write_buf_size);
    /* A named pipe has no COMMTIMEOUTS ioctl. Keep the initialized cache
     * at the nonblocking write setting so the actual write path can run. */
    CHECK(port->timeouts.WriteTotalTimeoutConstant == 0);
    for (unsigned int attempt = 0; attempt < 16; ++attempt) {
        CHECK(sp_nonblocking_write(port, payload, sizeof(payload)) == (int)sizeof(payload));
        if (port->writing) {
            CHECK(port->pending_write_size == sizeof(payload));
            /* A write may finish asynchronously without exhausting the
             * quota. Allow those completions instead of treating them as
             * the pending request which the later probes will cancel. */
            DWORD status = WaitForSingleObject(port->write_ovl.hEvent, 50);
            if (status == WAIT_TIMEOUT) {
                CHECK(!HasOverlappedIoCompleted(&port->write_ovl));
                return (attempt + 1) * sizeof(payload);
            }
            CHECK(status == WAIT_OBJECT_0);
        }
    }
    CHECK(0 && "pipe quota was not exhausted within the bounded writes");
    return 0;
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

static DWORD WINAPI delayed_peer_write(LPVOID context)
{
    HANDLE peer = *(HANDLE *)context;
    OVERLAPPED peer_write = {0};
    DWORD transferred;
    peer_write.hEvent = CreateEvent(NULL, TRUE, FALSE, NULL);
    CHECK(peer_write.hEvent != NULL);

    Sleep(250);
    const char byte = 'a';
    if (!WriteFile(peer, &byte, 1, NULL, &peer_write)) {
        CHECK(GetLastError() == ERROR_IO_PENDING);
        CHECK(WaitForSingleObject(peer_write.hEvent, 5000) == WAIT_OBJECT_0);
    }
    CHECK(GetOverlappedResult(peer, &peer_write, &transferred, FALSE));
    CHECK(transferred == 1);
    CHECK(CloseHandle(peer_write.hEvent));
    return 0;
}

static void check_registered_events(struct sp_event_set *set, struct sp_port *port)
{
    CHECK(set->count == 2);
    unsigned int read_handles = 0, write_handles = 0;
    for (unsigned int i = 0; i < set->count; ++i) {
        HANDLE handle = ((HANDLE *)set->handles)[i];
        if (handle == port->wait_ovl.hEvent) {
            CHECK(set->masks[i] == (SP_EVENT_RX_READY | SP_EVENT_ERROR));
            ++read_handles;
        } else {
            CHECK(handle == port->write_ovl.hEvent);
            CHECK(set->masks[i] == SP_EVENT_TX_READY);
            ++write_handles;
        }
    }
    CHECK(read_handles == 1 && write_handles == 1);
}

static void check_close(void)
{
    struct sp_port port;
    HANDLE peer = open_pipe(&port);
    start_pending_receive(&port);
    start_pending_write(&port);

    struct sp_event_set *set;
    CHECK(sp_new_event_set(&set) == SP_OK);
    CHECK(sp_add_port_events(set, &port, SP_EVENT_RX_READY | SP_EVENT_TX_READY | SP_EVENT_ERROR) == SP_OK);
    check_registered_events(set, &port);

    /* SP_OK alone cannot distinguish timeout, readiness, or a no-op wait.
     * With both requests pending, the first wait must spend its budget. */
    ULONGLONG start = GetTickCount64();
    CHECK(sp_wait(set, 100) == SP_OK);
    CHECK(GetTickCount64() - start >= 50);
    CHECK(!HasOverlappedIoCompleted(&port.wait_ovl));
    CHECK(!HasOverlappedIoCompleted(&port.write_ovl));

    /* Wake a second wait with a delayed byte, well before its deadline.
     * Check completion before joining the producer: joining could hide an
     * sp_wait that incorrectly returned before the byte arrived. */
    start = GetTickCount64();
    HANDLE producer = CreateThread(NULL, 0, delayed_peer_write, &peer, 0, NULL);
    CHECK(producer != NULL);
    CHECK(sp_wait(set, 10000) == SP_OK);
    ULONGLONG elapsed = GetTickCount64() - start;
    CHECK(elapsed >= 100 && elapsed < 9000);
    DWORD transferred;
    CHECK(GetOverlappedResult(port.hdl, &port.wait_ovl, &transferred, FALSE));
    CHECK(transferred == 1);
    CHECK(((unsigned char *)&port.events)[0] == 'a');
    CHECK(!HasOverlappedIoCompleted(&port.write_ovl));
    CHECK(WaitForSingleObject(producer, 5000) == WAIT_OBJECT_0);
    CHECK(CloseHandle(producer));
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

    /* A finite blocking write must spend its budget waiting for the
     * existing operation, without cancelling it or replacing its buffer. */
    BYTE *original_buffer = port.write_buf;
    DWORD original_size = port.pending_write_size;
    HANDLE original_event = port.write_ovl.hEvent;
    ULONGLONG start = GetTickCount64();
    CHECK(sp_blocking_write(&port, "a", 1, 100) == 0);
    CHECK(GetTickCount64() - start >= 50);
    CHECK(port.writing && !HasOverlappedIoCompleted(&port.write_ovl));
    CHECK(port.write_buf == original_buffer);
    CHECK(port.pending_write_size == original_size);
    CHECK(port.write_ovl.hEvent == original_event);

    CHECK(CancelIoEx(port.hdl, &port.write_ovl));
    CHECK(WaitForSingleObject(port.write_ovl.hEvent, 5000) == WAIT_OBJECT_0);
    /* A later write must report the cancelled operation rather than reuse
     * its buffer and attempt a fresh write. */
    CHECK(sp_nonblocking_write(&port, "a", 1) == SP_ERR_FAIL);
    CHECK(sp_last_error_code() == ERROR_OPERATION_ABORTED);
    CHECK(memcmp(original_buffer, payload, sizeof(payload)) == 0);
    CHECK(!port.writing);
    CHECK(sp_close(&port) == SP_OK);
    CHECK(CloseHandle(peer));
}

/* Drain exactly the bytes sent by one write, with a bounded wait for
 * each read. A byte-mode pipe can split a write at any boundary. */
static void read_pipe_exact(HANDLE peer, const BYTE *expected, size_t count)
{
    OVERLAPPED read = {0};
    read.hEvent = CreateEvent(NULL, TRUE, FALSE, NULL);
    CHECK(read.hEvent != NULL);
    BYTE buffer[4096];
    while (count) {
        DWORD requested = (DWORD)min(count, sizeof(buffer));
        if (!ReadFile(peer, buffer, requested, NULL, &read)) {
            CHECK(GetLastError() == ERROR_IO_PENDING);
            CHECK(WaitForSingleObject(read.hEvent, 5000) == WAIT_OBJECT_0);
        }
        DWORD received;
        CHECK(GetOverlappedResult(peer, &read, &received, FALSE));
        CHECK(received > 0 && received <= requested);
        CHECK(memcmp(buffer, expected, received) == 0);
        count -= received;
        expected += received;
    }
    CHECK(CloseHandle(read.hEvent));
}

static void check_write_reuse(void)
{
    struct sp_port port;
    HANDLE peer = open_pipe(&port);
    size_t submitted = start_pending_write(&port);
    BYTE *original_buffer = port.write_buf;

    /* Drain every accepted payload, including any previous write that
     * completed while filling the pipe, to finish the pending operation. */
    for (size_t i = 0; i < submitted; i += sizeof(payload))
        read_pipe_exact(peer, payload, sizeof(payload));
    CHECK(WaitForSingleObject(port.write_ovl.hEvent, 5000) == WAIT_OBJECT_0);
    CHECK(HasOverlappedIoCompleted(&port.write_ovl));
    CHECK(port.writing);

    /* Reuse the buffer through the normal API only after it harvests
     * the previous completion. The new payload must reach the peer. */
    static const BYTE marker[] = {99, 123, 42};
    CHECK(sp_nonblocking_write(&port, marker, sizeof(marker)) == (int)sizeof(marker));
    CHECK(port.write_buf == original_buffer);
    read_pipe_exact(peer, marker, sizeof(marker));
    CHECK(sp_drain(&port) == SP_OK && !port.writing);
    CHECK(sp_close(&port) == SP_OK);
    CHECK(CloseHandle(peer));
}

static void check_failed_submission(void)
{
    struct sp_port port;
    HANDLE peer = open_pipe(&port);
    port.write_buf_size = 1;
    port.write_buf = malloc(port.write_buf_size);
    CHECK(port.write_buf);
    CHECK(CloseHandle(peer));

    /* Broken-pipe writes cannot leave a pending request, so TX must
     * remain signaled for a future wait even when submission fails. */
    for (int blocking = 0; blocking <= 1; ++blocking) {
        enum sp_return result = blocking ? sp_blocking_write(&port, "a", 1, 0)
                                        : sp_nonblocking_write(&port, "a", 1);
        CHECK(result == SP_ERR_FAIL);
        DWORD error = sp_last_error_code();
        CHECK(error == ERROR_NO_DATA || error == ERROR_BROKEN_PIPE ||
              error == ERROR_PIPE_NOT_CONNECTED);
        CHECK(!port.writing);
        CHECK(WaitForSingleObject(port.write_ovl.hEvent, 0) == WAIT_OBJECT_0);
    }
    CHECK(sp_close(&port) == SP_OK);
}

int main(void)
{
    check_close();
    check_write_failure();
    check_write_reuse();
    check_failed_submission();
    return 0;
}
