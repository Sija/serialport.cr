# serialport.cr [![Build Status](https://travis-ci.org/Sija/serialport.cr.svg?branch=master)](https://travis-ci.org/Sija/serialport.cr)

Crystal bindings for [libserialport](http://sigrok.org/wiki/Libserialport): cross-platform library for accessing serial ports.

## Installation

### Prerequisites

  * Crystal 1.x (tested with 1.22.1)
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
normally. Edit only the snapshot inside the block. Reuse a single snapshot
when inspecting several settings to avoid repeated device reads.

Use `port.update_config { |changes| changes.baudrate = 115200 }` to apply
only the settings you assign, without reading the device first. Unassigned
fields in the block contain libserialport’s ignore values, such as `-1` for
baud rate. Both block APIs skip the save if the block raises.

Read methods accept a byte count and return `Bytes`, or accept a writable
`Bytes` buffer and return the number of bytes filled. Writes return the number
of bytes sent. Check for partial transfers. Zero-length operations return
immediately. Blocking reads and writes take a `Time::Span` timeout. Omitting it
or passing `Time::Span::ZERO` waits indefinitely for nonempty operations.
Positive durations round up to whole milliseconds. Negative durations and
values above `UInt32::MAX.milliseconds` raise `ArgumentError`.
Blocking calls occupy the calling thread. Use the nonblocking methods when
other fibers need to run on that thread.

### Waiting for events

Use `port.wait(:rxready, timeout: 1.second)` before `port.nonblocking_read(buffer)`
to avoid repeatedly polling an idle port. You can also wait for `:txready` or
combine flags such as `LibSerialPort::Event::RXREADY | LibSerialPort::Event::ERROR`.
The native wait blocks the calling thread and returns on either an event or
a timeout. Always check the subsequent operation’s result. A zero timeout
waits indefinitely.

### Ownership and concurrency

Each port owns its native descriptor. `port.dup` creates an independent closed
port for the same device. `config.dup` copies all settings. Keep the owner
alive while using a borrowed pointer or handle. Close ports explicitly or
use block-scoped `Port.open`. If both the operation and cleanup fail, the
operation exception propagates and the close failure is logged.

Separate ports may be used concurrently. A shared port permits one reader
and one writer at the same time. The wrapper does no locking. Coordinate
access across threads and fibers, including across yields in a block.

- Reads include input queue checks, input-only flushes and RX-only waits.
- Writes include output queue checks, output-only flushes, drain and TX-only waits.
- Serialize all other operations with respect to both sides, including open,
  close, configuration, signals, combined waits and flushing both buffers.
  Wait for active I/O to finish before closing. Use finite timeouts if a
  worker needs to stop on request.

For repeated reads, reuse a writable buffer. An allocating read returns a
slice that can retain the entire requested allocation even after a short
read. Copy just the received bytes if you need to keep them independently.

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
- Missing descriptions, USB strings and Bluetooth addresses return `nil`.
- Set flow control with `flowcontrol=`. Read `rts`, `cts`, `dtr`, `dsr` and
  `xon_xoff` individually because custom combinations have no single preset.
- Native port and configuration structs are opaque. Use the public accessors
  instead of `wrapped` or `ptr`. For FFI, `to_unsafe` returns a borrowed pointer.
- Configure Crystal's `Log` source `serialport` instead of setting `DEBUG=1`.

## Development

Run `crystal spec`. The loopback tests require a dedicated serial port with
TX connected to RX. They change the port settings, flush buffers and write
test bytes. To include them, run `SERIALPORT_LOOPBACK=/dev/ttyUSB0 crystal spec`.
The macOS pseudo-terminal tests need no hardware.

## Contributing

1. Fork it ( https://github.com/sija/serialport.cr/fork )
2. Create your feature branch (git checkout -b my-new-feature)
3. Commit your changes (git commit -am 'Add some feature')
4. Push to the branch (git push origin my-new-feature)
5. Create a new Pull Request

## Contributors

- [@Sija](https://github.com/Sija) Sijawusz Pur Rahnama - creator, maintainer
