# serialport.cr

Crystal bindings for [libserialport](http://sigrok.org/wiki/Libserialport): cross-platform library for accessing serial ports.

## Installation

### Prerequisites

  * Crystal >= 1.19.0 and < 2.0.0
  * libserialport >= 0.1.1

To install the latest libserialport, you can use `homebrew` or `apt-get`, depending on the platform:

#### Mac OS X

```
$ brew install libserialport
```

#### Debian/Ubuntu

```
$ apt-get install libserialport-dev
```

### Shard

Add this to your application's `shard.yml`:

```yaml
dependencies:
  serialport:
    github: sija/serialport.cr
```

## Usage

```crystal
require "serialport"

SerialPort::Port.list.each { |port| puts port.name }

SerialPort::Port.open("/dev/ttyUSB0", :read_write) do |port|
  port.configure do |config|
    config.baudrate = 115200
    config.bits = 8
    config.parity = :none
    config.stopbits = 1
    config.flowcontrol = :none
  end

  buffer = Bytes.new(1024)
  count = port.blocking_read_next(buffer, timeout: 500.milliseconds)
  STDOUT.write(buffer[0, count])
end
```

The block closes the port even if an exception escapes. Direct setters such as
`port.baudrate = 9600` take effect immediately. Use `configure` for several
changes. It reads a fresh snapshot and applies it once if the block completes
normally. Reuse a single snapshot when inspecting several settings to avoid
repeated device reads.

Inside `configure`, edit the yielded snapshot. Direct port setters, `save`,
and nested `configure` or `update_config` calls on that port raise
`SerialPort::ConfigurationConflictError` before writing. Otherwise the
outer snapshot could silently overwrite the intervening change. This guard
only applies while editing a full snapshot. Independent partial updates may
nest, and the last save wins for fields assigned by both updates.

Use `port.update_config { |changes| changes.baudrate = 115200 }` for independent
settings. This skips fetching a separate snapshot. The native save may still
read the device. Unassigned fields contain ignore values such as `-1` for
baud rate.

For a flow-control preset, use `port.flowcontrol = :none` or
`port.configure { |config| config.flowcontrol = :none }`. Switching away
from hardware handshaking depends on the existing RTS and DTR settings.
A partial update with `flowcontrol = :none` can leave those lines unchanged.
Use individual line setters in a partial update when you know the desired
state of each line.

Both configuration blocks require an open port and skip the save if the
block raises. If the port closes or reopens during a block, the attempted
save raises `SerialPort::ClosedError` before applying any changes to the new
connection. A native save failure can leave some settings applied. Read a
fresh snapshot before deciding how to recover.

Read methods accept a byte count and return `Bytes`, or accept a writable
`Bytes` buffer and return the number of bytes filled. Writes return the number
of bytes the operating system accepted for transmission. Check for partial
transfers. If physical transmission matters, call `port.drain` after the OS
accepts all the bytes. The write timeout does not limit how long `drain`
can block, and draining does not confirm receipt by the remote device.

Zero-length operations return
immediately. Blocking reads and writes take a `Time::Span` timeout. Omitting it
or passing `Time::Span::ZERO` waits indefinitely for nonempty operations.
Positive durations round up to whole milliseconds. Negative durations and
values above `UInt32::MAX.milliseconds` raise `ArgumentError`. On Windows,
`blocking_read_next` and event waits accept at most
`(UInt32::MAX - 1).milliseconds` after rounding. Full reads and writes
retain the entire range.
Blocking calls occupy the calling thread. Use the nonblocking methods when
other fibers need to run on that thread.

### Waiting for events

Use `port.wait(:rxready, timeout: 1.second)` before `port.nonblocking_read(buffer)`
to avoid repeatedly polling an idle port. You can also wait for `:txready` or
combine flags such as `LibSerialPort::Event::RXREADY | LibSerialPort::Event::ERROR`.
The native wait blocks the calling thread and returns on either an event or
a timeout. Always check the subsequent operation’s result. A zero timeout
waits indefinitely. On Windows, receive and error events share a handle,
so either event can wake a receive wait.

For repeated waits, register one or more open ports once. The set retains
each port until the set closes. Combine flags in one registration per port.

```crystal
SerialPort::EventSet.open do |events|
  events.add(port, :rxready)
  buffer = Bytes.new(1024)
  10.times do
    events.wait(100.milliseconds)
    count = port.nonblocking_read(buffer)
    STDOUT.write(buffer[0, count]) if count > 0
  end
end
```

With multiple ports, check each one after the wait. Serialize access to
the set and coordinate with every registered port. Close the set before
closing any port. A closed or reopened port invalidates the registration
even if the OS reuses its handle. The next add or wait closes the stale set
and raises `SerialPort::ClosedError`. A native registration failure also
closes the set. Sets cannot be duplicated.

### Ownership and concurrency

Each port owns its native descriptor. `port.dup` creates an independent closed
port for the same device. `config.dup` copies all settings. Keep the owner
alive while using a borrowed pointer or handle. Close ports explicitly or
use block-scoped `Port.open`. If both the operation and cleanup fail, the
operation exception propagates and the library attempts to log the close
failure. A failed close retires that port permanently because the OS may
already have released its handle. `closed?` includes both reusable closed
ports and retired ports. When `retired?` is true, construct a fresh port
to reconnect.

Separate ports may be used concurrently. A shared port permits one reader
and one writer at the same time. The wrapper does no locking. Coordinate
access across threads and fibers, including across yields in a block.

- Reads include input queue checks and input-only flushes. Writes include
  output queue checks, drain and output-only flushes.
- Register events with exclusive access. Only a pre-registered
  `EventSet#wait` using RX-only or TX-only events qualifies as a read or
  write respectively. Serialize `Port#wait` with other operations because
  it registers events on every call.
- Serialize all other operations with respect to both sides, including open,
  close, configuration, signals, combined waits and flushing both buffers.
  Wait for active I/O to finish before closing. Use finite timeouts if a
  worker needs to stop on request.

For repeated reads, reuse a writable buffer. An allocating read returns a
slice that can retain the entire requested allocation even after a short
read. Copy just the received bytes if you need to keep them independently.

### Errors

- Rescue `::ArgumentError` for invalid wrapper inputs such as a negative
  timeout, a read-only destination or an empty event mask.
- Rescue `SerialPort::ArgumentError` for native argument errors and
  operations that require an open device. It inherits from `SerialPort::Error`,
  which exposes the native return code through `rc`. OS failures additionally
  expose `SerialPort::OSError#code`.
- Rescue `SerialPort::ClosedError` for retired handles and closed or stale
  event sets.
- Rescue `SerialPort::ConfigurationConflictError` for conflicting writes
  inside `configure`. `SerialPort::Exception` covers configuration conflicts,
  closed resources and native errors.

## Migration

- Replace integer timeouts such as `timeout_ms: 500` with `timeout: 500.milliseconds`.
- Pass enum values or symbol literals such as `port.open(:read_write)`,
  `port.flush(:both)` and `config.parity = :even`. Crystal auto-casts literals.
  For a runtime `Symbol`, convert it explicitly with the corresponding enum,
  for example `config.parity = LibSerialPort::Parity.parse(value.to_s)`.
- Replace `port.config.baudrate = rate` followed by `port.save` with
  `port.configure { |config| config.baudrate = rate }`. Each `port.config`
  returns a new snapshot. To apply one explicitly, pass it to
  `port.save(snapshot)`. Saving an older snapshot can overwrite newer settings.
- Missing descriptions, USB metadata and Bluetooth addresses return `nil`.
  On non-USB ports, `usb_vid_pid` and `usb_bus_address` now return `nil`
  instead of raising `SerialPort::ArgumentError`.
- Set flow control with `flowcontrol=`. Read `rts`, `cts`, `dtr`, `dsr` and
  `xon_xoff` individually because custom combinations have no single preset.
- Native port and configuration structs are opaque. Use the public accessors
  instead of `wrapped` or `ptr`. For FFI, `to_unsafe` returns a borrowed pointer.
- For native tracing set `LIBSERIALPORT_DEBUG=1`. Crystal's `serialport` log
  source reports cleanup failures while another exception is in flight.
  The old `DEBUG=1` switch has been removed.

## Development

Run `crystal spec` with Crystal 1.19.0 and the latest supported 1.x version.
The loopback tests require a dedicated serial port with
TX connected to RX. They change the port settings, flush buffers and write
test bytes. To include them, run `SERIALPORT_LOOPBACK=/dev/ttyUSB0 crystal spec`.
The macOS pseudo-terminal tests and Unix pipe event tests need no hardware.

## Contributing

1. Fork it ( https://github.com/sija/serialport.cr/fork )
2. Create your feature branch (git checkout -b my-new-feature)
3. Commit your changes (git commit -am 'Add some feature')
4. Push to the branch (git push origin my-new-feature)
5. Create a new Pull Request

## Contributors

- [@Sija](https://github.com/Sija) Sijawusz Pur Rahnama - creator, maintainer
