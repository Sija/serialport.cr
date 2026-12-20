# serialport.cr [![CI](https://github.com/Sija/serialport.cr/actions/workflows/ci.yml/badge.svg)](https://github.com/Sija/serialport.cr/actions/workflows/ci.yml) [![Releases](https://img.shields.io/github/release/Sija/serialport.cr.svg)](https://github.com/Sija/serialport.cr/releases) [![License](https://img.shields.io/github/license/Sija/serialport.cr.svg)](https://github.com/Sija/serialport.cr/blob/master/LICENSE)

Crystal bindings for [libserialport](http://sigrok.org/wiki/Libserialport): cross-platform library for accessing serial ports.

## Installation

### Prerequisites

  * Crystal >= 1.19.0 and < 2.0.0
  * libserialport >= 0.1.1

Both 0.1.1 and [0.1.2](https://github.com/sigrokproject/libserialport/blob/bc8f88ef3399b76da7992a99badebada419d0e19/NEWS#L1-L38)
are supported. `SerialPort.lib_version` returns the native library's own
version string. The 0.1.2 release header still reports `0.1.1`, so don't
use this string to select behavior.

To install the latest libserialport, you can use `homebrew` or `apt-get`, depending on the platform:

#### macOS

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

SerialPort::Port.each_name { |name| puts name }

SerialPort::Port.open("/dev/ttyUSB0", :read_write) do |port|
  port.configure(baud_rate: 115200, data_bits: 8, parity: :none,
    stop_bits: 1, flow_control: :none)

  buffer = Bytes.new(1024)
  port.read_some(buffer, timeout: 500.milliseconds) do |bytes|
    STDOUT.write(bytes)
  end
end
```

### Choosing an operation

| Intent | API |
| --- | --- |
| Iterate names or get an array | `Port.each_name`, `Port.names` |
| Discover ports with metadata | `Port.each`, `Port.find` |
| Open for the duration of a block | `Port.open { ... }` |
| Read or edit a snapshot | `read_config`, `configure` |
| Temporarily change settings | `with_config { ... }` |
| Apply independent changes or reusable settings | `update_config`, `apply_config` |
| Verify requested settings | `Config#matches?` |
| Read immediately into a buffer or collect queued input | `read_nonblock`, `read_available` |
| Wait for any input or collect up to a requested size | `read_some`, `read_up_to` |
| Accept a partial write | `write_up_to`, `write_nonblock` |
| Wait for transmission or discard queued bytes | `drain`, `discard` |

### Opening and discovering ports

`Port.new` and both forms of `Port.open` accept a device name as a `String`
or a `Path`. A path is passed to the native library as written, without
normalization by the wrapper. On POSIX, libserialport 0.1.2 resolves symlinks
when `realpath` is available. The port's `name` is a `String` and may differ
from the supplied path. A missing path can fail at lookup, before opening.

```crystal
device = Path["/dev", "ttyUSB0"]
SerialPort::Port.open(device, :read) do |connection|
  puts connection.name
end
```

`Port.open` closes the port when the block exits, even on an exception.
Without a block, it returns an open port that you must close. `Port.new`
returns a closed port. Use `port.open?` to check its state. `port.mode` reports
the current access mode, not readiness, and is `nil` when closed.

With libserialport 0.1.2, POSIX opens request exclusive access where
supported. Reuse an open connection rather than opening the same device
twice. On 0.1.2, failed lock attempts can leak descriptors.
The wrapper cannot safely close an unowned handle after a failed open.

When the OS reports a baud rate of zero at open, 0.1.2 substitutes 9600.
Set the baud rate explicitly if your protocol requires a particular speed.

`port.readable?` and `port.writable?` report the access mode requested
when opening the port. Both return `false` when closed. They do not check
whether the device is still connected, whether data or output space is
available, or whether the OS will accept the next operation.

For example, check the mode before attempting an immediate read. Even on
a readable port, the block runs only if bytes were received:

```crystal
if port.readable?
  buffer = Bytes.new(1024)
  port.read_nonblock(buffer) { |bytes| STDOUT.write(bytes) }
end
```

`Port.each_name`, `Port.names`, `Port.size` and `Port.empty?` avoid copying
native port descriptors. So do `Port.any?`, `Port.none?` and `Port.one?` without
a block or pattern. Each call obtains a fresh list. If you need both
names and a count, use `names = SerialPort::Port.names` and `names.size`.

For an iterator, use `SerialPort::Port.names.each`. The array is built up
front and the native list is released before iteration starts. Use
`Port.each_name` with a block to stop early without building an array.

Devices can appear or disappear between calls. Use `SerialPort::Port.first?`
to select a port in one enumeration rather than checking `empty?` and then
calling `first`. For several queries, keep one snapshot:

```crystal
ports = SerialPort::Port.to_a
puts ports.size
ports.each { |device| puts device.name }
```

`Port.each` yields independent, closed descriptors. A snapshot does not keep
a device connected, so opening it can still fail. To stop at the first USB
port and open it for the duration of a block:

```crystal
if device = SerialPort::Port.find(&.transport.usb?)
  device.open do |port|
    puts port.read_config.baud_rate
  end
end
```

Without a block, `port.open(mode)` returns `false` if already open, even when
the requested mode differs. It never changes the current mode. Close and
reopen the port to switch modes.

A scoped open rejects an already-open port and closes only the connection
it opened. If you close and reopen the device inside the block, you own the
replacement connection.

Missing descriptions, USB metadata and Bluetooth addresses return `nil`.
Use `port.usb_ids` for `vendor_id` and `product_id`, `port.usb_location` for
`bus` and `address`, and `port.usb_serial_number` for the serial number.

### Configuration

| Intent | API |
| --- | --- |
| Inspect current device settings | `port.read_config` |
| Apply a reusable configuration | `port.apply_config(settings)` |
| Change independent settings without reading a snapshot | `port.update_config` |
| Edit a fresh device snapshot and apply it | `port.configure` |
| Change settings temporarily | `port.with_config` |
| Derive a copy, optionally clearing fields with `nil` | `config.with` |
| Combine configurations, ignoring unspecified fields | `config.merge` |

Use `data_bits` from 5 through 8 and `stop_bits` of 1 or 2. Other counts
raise `ArgumentError` before reaching the driver. A device may impose
further restrictions on combinations of settings.

Passing a reusable `Config` as `settings` never modifies it. The block forms
differ in what they yield and whether they restore the previous settings.

| Operation | Snapshot reads | Writes | Block receives | On scope exit |
| --- | ---: | --- | --- | --- |
| `read_config` | 1 | None | — | — |
| `port.baud_rate = 9600` | 0 | One immediate setting | — | — |
| `apply_config(settings)` | 0 | Specified fields | — | — |
| `update_config` | 0 | Specified fields | Partial config, if given a block | — |
| `configure(settings)` | 1 if settings or a preset are supplied | Updated snapshot | — | — |
| `configure(settings) { ... }` | 1 | Edited snapshot | Fresh snapshot | — |
| `with_config(settings) { ... }` | 1 | Temporary snapshot if overrides were supplied | Open port | Restore known settings when possible |

Counts refer to calls made by the wrapper, excluding code in your block.
The native library may read the device even for a partial write. Each
nonempty configuration takes one write; restoration is a separate write.
Empty configurations skip the write. Without a block, `configure` skips the
read as well if there are no settings or preset to apply. A `flow_control:`
preset alone counts as an update, even with an empty configuration.

Use `configure` to edit a fresh snapshot with keywords, a block, or both.
Non-nil keywords are applied to the snapshot before the block runs. The
block can override them. Do not combine a `flow_control` preset with
individual `rts`, `cts`, `dtr`, `dsr` or `xon_xoff` settings, whether supplied
as keywords or in a reusable configuration. To set a line after switching
presets, assign it in the block:

```crystal
port.configure(baud_rate: 115200, flow_control: :none) do |settings|
  settings.rts = :on
end
```

The snapshot is applied once if the block completes normally.

Use `port.configure(settings)` to overlay a reusable configuration on a fresh
device snapshot. The block edits that snapshot, not `settings`. If you only
want to write the specified fields without a snapshot, use
`port.apply_config(settings)` instead.

```crystal
settings = SerialPort::Port::Config.new(baud_rate: 19200, parity: :even)
port.configure(settings, flow_control: :none) do |snapshot|
  snapshot.stop_bits = 2
end
```

Each `port.read_config` call reads a fresh `SerialPort::Port::Config` snapshot.
Reuse it to inspect several settings. Applying a snapshot with
`port.apply_config(snapshot)` can overwrite changes made since it was read.

Crystal auto-casts symbol literals such as `config.parity = :even`. For a
runtime symbol, use `config.parity = SerialPort::Parity.parse(value.to_s)`.

Inside `configure`, edit the yielded snapshot. Direct port setters, `apply_config`,
and nested `configure`, `with_config` or `update_config` calls on that connection raise
`SerialPort::ConfigurationConflictError` before writing. Otherwise the
outer snapshot could silently overwrite the intervening change. This guard
only applies to the original connection. A replacement connection can be
configured independently. Independent partial updates may
nest, and the last update wins for fields assigned by both updates.

For independent settings, `update_config` starts with just the supplied
keywords, not a device snapshot. Edit the partial configuration in the
block before the single write:

```crystal
port.update_config(baud_rate: 115200, data_bits: 8, parity: :none) do |changes|
  changes.stop_bits = 1
end
```

Assigning `nil` to a field removes it from the update. If the block clears
all fields, nothing is written.

To reuse settings across devices, start with defaults, override them for one
connection, then read back the settings you asked the device to apply:

```crystal
defaults = SerialPort::Port::Config.new(
  baud_rate: 9600, data_bits: 8, parity: :none, stop_bits: 1,
)
settings = defaults.with(baud_rate: 115200)
port.apply_config(settings)

unless port.read_config.matches?(settings)
  raise "Unexpected serial port configuration"
end
```

`defaults` still has its original baud rate.
Unspecified fields in `settings` are ignored, but an unspecified value in the
device snapshot does not match a requested value. For a one-off check,
`port.read_config.matches?(baud_rate: 115200, parity: :none)` skips creating
a second configuration. Omitted or `nil` expectations are ignored.

To compare two snapshots exactly, use `current.same_settings?(previous)`.
Unlike `matches?`, this compares every field, including unspecified values
on both sides.

Inspecting a configuration shows its lifetime, not its settings. To debug
the current device settings, read a snapshot explicitly:

```crystal
values = port.read_config.to_named_tuple
pp values
```

You can compare these values or pass them to `port.update_config(**values)`.
For lookup by a runtime symbol, use `settings.to_h`. This independent hash
includes every field. Use `settings.to_h.compact` to omit unspecified fields.

When all settings are unspecified,
`settings.empty?` is true. Both `apply_config` and `update_config` still
validate the connection but skip the native write.

Use `settings.clear` to unset every field and reuse the same configuration.
It returns `settings` and does not change the device.

To change a copy, use `fast = defaults.with(baud_rate: 115200, parity: nil)`.
Omitted settings are copied. Here `parity: nil` clears the setting in `fast`
so applying it will not change the device’s parity.

When assignment order matters, edit a copy in a block. `with` applies any
keyword overrides before yielding, then returns that same copy. Here the
block sees the new baud rate and `defaults` stays unchanged:

```crystal
variant = defaults.with(baud_rate: 115200) do |settings|
  settings.flow_control = :none
  settings.rts = :on
end
```

A typed proc can reuse the same edits on a copy, a device snapshot, or a
partial update. Choose one operation depending on what should change:

```crystal
configure_lines = ->(settings : SerialPort::Port::Config) do
  settings.parity = :even
  settings.stop_bits = 1
end

variant = defaults.with(baud_rate: 115200, &configure_lines)
port.configure(baud_rate: 115200, &configure_lines)
port.update_config(&configure_lines)
```

Use `defaults.merge(overrides)` to build an independent configuration or
`defaults.merge!(overrides)` to update and return `defaults` in place.
Both methods also accept typed keywords directly, without allocating an
intermediate configuration. Omitted and `nil` fields leave existing settings
unchanged. This differs from `with`, where an explicit `nil` clears the field.

```crystal
fast = defaults.merge(baud_rate: 115200, parity: nil) # Keeps the original parity
fast.merge!(parity: :even, stop_bits: 2)             # Updates fast in place
```

With either a configuration or keywords, pass a block to `merge` or `merge!`
to resolve fields specified by both inputs.
Return a value of the field's type or `nil` to clear it. Both methods snapshot
the inputs before calling the block. `merge!` waits until every conflict is
resolved and validated before writing any fields. It cannot undo changes
the block makes directly.

In an inline resolver, `next value` resolves just the current field. A bare
`next` returns `nil`, clearing that field. Use `break :cancelled` to stop the
merge and return `:cancelled`, or `return` to exit the enclosing method.
Like raising an exception, both exits stop `merge!` before it writes anything.

For example, keep the current baud rate but prefer the incoming value for
other overlapping fields:

```crystal
overrides = SerialPort::Port::Config.new(baud_rate: 4800, parity: :even)
merged = defaults.merge(overrides) do |field, current, incoming|
  field == :baud_rate ? current : incoming
end
```

Unlike typed keyword arguments, a resolver's return value does not auto-cast
symbols to enums. Return the enum itself, for example:

```crystal
merged.merge!(baud_rate: 4800, parity: :even) do |field, _, incoming|
  field == :parity ? SerialPort::Parity::None : incoming
end
```

An unspecified field reads as `nil`. Setting a field to `nil` removes it
from the configuration; it does not reset that setting on the device.

| Operation | What changes | Returns | Omitted field | Meaning of `nil` |
| --- | --- | --- | --- | --- |
| `Config.new` | New configuration | New config | Unspecified | Unspecified |
| `config.with` | Independent copy | Edited copy | Copied | Cleared in copy |
| `config.merge` | Independent copy | Merged copy | Copied | Ignored |
| `config.merge!` | Receiver | Receiver | Preserved | Ignored |
| `merge` / `merge!` resolver | Conflicting field | Replacement value | Block not called | Returning `nil` clears the field |
| `port.configure` | Device via snapshot | `nil` | Preserved | Ignored |
| `port.update_config` | Specified device settings | `nil` | Not written | Ignored |
| `port.with_config` | Device for the block | Block result | Preserved | Ignored |

Except for the resolver row, the last two columns describe keyword inputs before any block edits.
A flow-control preset can change multiple handshake fields together.
Both configuration and direct setters reject negative
values, undefined enum members and explicit `Invalid` sentinels. Device-specific
constraints are checked when the settings are applied.


For a flow-control preset, use `port.flow_control = :none` or
`port.configure { |config| config.flow_control = :none }`. Switching away
from hardware handshaking depends on the existing RTS and DTR settings.
A partial update with `flow_control = :none` can leave those lines unchanged.
Use individual line setters in a partial update when you know the desired
state of each line. Read `rts`, `cts`, `dtr`, `dsr` and `xon_xoff` individually
to inspect the active flow control settings.

The `configure` and `update_config` blocks require an open port and skip
applying changes if the block raises. Closing or reopening the port during
a block raises
`SerialPort::ClosedError` when the block completes. A native failure can
leave some settings applied. Read a fresh snapshot before deciding how to
recover.

### Temporary settings

Use `with_config` to change settings for one operation. It accepts the same
keywords as `configure`, yields the open port and returns the block result:

```crystal
reply = port.with_config(baud_rate: 9600, parity: :even) do |connection|
  connection.read_some(1, timeout: 1.second)
end
```

You can also pass a reusable configuration. Only specified fields override
the current settings, and the configuration itself stays unchanged:

```crystal
slow = SerialPort::Port::Config.new(baud_rate: 9600)
port.with_config(slow, flow_control: :none) { |connection| connection.write_up_to(Bytes[0x55_u8]) }
```

Each scope reads one snapshot. Nested scopes restore the enclosing settings.
Without overrides, `with_config` skips the initial write but still reapplies
a nonempty snapshot once on exit, even if the block made no changes. This
also restores changes made by direct setters such as `port.baud_rate = 9600`.
Serialize access throughout the scope: restoration can overwrite other
changes to that connection.

Restoration is best effort, not a transaction. The port attempts to reapply
known settings on exit, even if the initial write partially failed. It cannot
restore unspecified fields or a connection that was closed or replaced.
For example, if the original parity was `nil`, temporary `:even` parity can
remain in effect after the block. A restoration failure propagates after a
successful operation.

### Scoped operations

These methods yield the resource and return the block result. Cleanup runs
on normal return, early exit or exception, from the innermost scope out.

| Block form | Yields | Cleanup |
| --- | --- | --- |
| `Port.open` or `port.open` | Open port | Close the connection opened by the block form |
| `port.with_config` | Same port | Reapply the original snapshot |
| `port.with_break` | Same port | Release the break |

For example, this releases the break before restoring the baud rate, then
closes the port:

```crystal
SerialPort::Port.open("/dev/ttyUSB0") do |port|
  port.with_config(baud_rate: 9600) do |connection|
    connection.with_break { sleep 100.milliseconds }
  end
end
```

Port cleanup never acts on a replacement connection. If a port block raises
and cleanup also fails, the block exception takes precedence and the cleanup
failure is logged.

### Transport and signals

Use `port.transport.usb?`, `port.transport.bluetooth?` or
`port.transport.native?` to identify the transport without opening the port.
On an open port, query the input lines once to check several flags from
the same snapshot:

```crystal
signals = port.signals
puts "Ready" if signals.cts? && signals.dsr?
puts "Carrier detected" if signals.dcd?
puts "Ringing" if signals.ri?
```

### Break conditions

Use `port.send_break(100.milliseconds)` for a timed break. The duration
must be positive. To control the interval yourself, use
`port.with_break { sleep 100.milliseconds }`. The block receives the port
and returns its result to the caller. Both forms release the break on
exceptions without touching a replacement connection.

`port.break_active?` reports whether this wrapper has asserted a break on
the current connection. It does not query the hardware.

Do not nest scoped breaks or manually start or end one inside a scoped
break. Serialize access to the port while the scope is active, including
while the fiber sleeps.

### Reading and writing

`port.read_available(max: 4096)` takes a snapshot of the input queue size,
then reads at most that many bytes without waiting, capped at 4096 bytes.
Omit `max` to use the full queue size. The result can be shorter, including
an empty slice. A zero limit skips I/O; a negative limit is invalid.
An empty queue skips the read, so `read_available` cannot reliably detect
a disconnect. Use `read_nonblock` with a nonempty buffer.

Buffer-oriented reads accept a byte count and return `Bytes`, or fill a
writable `Bytes` buffer and return the number of bytes read.

Use `port.read_available(buffer)` to cap the queue snapshot at the buffer's
capacity without allocating a destination. Like `read_some`, `read_up_to`
and `read_nonblock`, it accepts a block with a writable buffer:

```crystal
buffer = Bytes.new(4096)
count = port.read_available(buffer) { |bytes| STDOUT.write(bytes) }
```

These methods return the count and yield only when it is positive.
The yielded bytes share the buffer. Use `bytes.dup` to keep them across reads.

For a nonempty request with a finite timeout, choose by when the read should
finish and what happens if only part of the input arrives:

| Method | When it returns | No bytes by timeout | Partial input |
| --- | --- | --- | --- |
| `read_nonblock` | Immediately | No timeout | Returns available bytes or count |
| `read_some` | First available data | Empty slice or zero | Returns bytes or count immediately |
| `read_up_to` | Full request or timeout | Empty slice or zero | Returns bytes or count at timeout |

An expired `deadline.remaining` raises
`SerialPort::DeadlineExceededError` before the read starts.

`write_up_to` waits for the OS to accept all bytes or a timeout.
`write_nonblock` returns immediately. Both return the accepted byte count.
A full output buffer returns zero from `write_nonblock`. Check for partial transfers. Use `bytes_available` and `bytes_to_write` to
inspect the input and output queue sizes.

Call `port.drain` to wait for physical transmission. It has no timeout and
does not confirm receipt. **`discard` drops queued data.** Explicitly select
`port.discard(:input)`, `port.discard(:output)` or `port.discard(:both)`.

Zero-length transfers have no data to move, so they skip I/O and do not
require an open port. Explicit timeouts are still validated first.
Configuration changes always check that the connection is open and permits
configuration, even when there is nothing to write.

| Request on a closed port | Result |
| --- | --- |
| `read_up_to(0)`, `read_available(max: 0)` | Empty slice |
| `read_nonblock(Bytes.empty)`, `write_up_to("")` | `0` |
| `apply_config(empty_config)`, `update_config`, `configure` | `SerialPort::ClosedError` |

Blocking reads and writes take a `Time::Span?` timeout. Omitting it or
passing `nil` waits indefinitely.
Positive durations round up to whole milliseconds. Nonpositive durations and
values above the operation's limit raise `ArgumentError`. Reads and writes that
wait for a byte count accept up to `SerialPort::MAX_TRANSFER_TIMEOUT`
(`UInt32::MAX.milliseconds`). For `read_some`, use
`SerialPort::MAX_READINESS_TIMEOUT`, which is one millisecond shorter on
Windows and identical elsewhere. For example, cap a long wait with
`deadline.remaining(max: SerialPort::MAX_READINESS_TIMEOUT)`.

On POSIX, blocking reads and writes require a descriptor below
`FD_SETSIZE` because the native library uses `select`. Higher descriptors
raise `SerialPort::UnsupportedOperationError`; use nonblocking I/O instead.

Blocking calls occupy the calling thread. Use the nonblocking methods when
other fibers need to run on that thread.

Allocating reads accept any integer width for byte counts and for
`read_available(max:)`. Values outside `0..Int32::MAX` raise `ArgumentError`.
Use a smaller protocol-specific limit before allocating from a wire length.

### Sharing a deadline

Use `SerialPort::Deadline.new(1.second)` and pass `deadline.remaining` to each transfer for one monotonic budget. Never pass `remaining?` directly as a timeout because its expiration result, `nil`, requests an indefinite wait.

### Ownership and concurrency

Each port owns its native descriptor. `port.dup` creates an independent closed
port for the same device. Use `SerialPort::Port.copy_from(ptr)` to copy a
borrowed native descriptor without taking ownership of it. `config.dup`
copies all settings.

`port.handle` borrows the open connection’s OS handle. Use `port.handle?` to
get `nil` instead of raising when the port is closed or retired. Native
errors still raise. Keep the owner alive while using a borrowed pointer from
`to_unsafe` or a handle. Never close the borrowed handle or use it after the
connection closes.

Close ports explicitly or use block-scoped `Port.open`. If the operation and
cleanup both fail, the library propagates the operation exception and tries
to log the close failure. A failed close retires that port permanently because the OS may
already have released its handle. `closed?` includes both reusable closed
ports and retired ports. Use `reopenable?` to identify a reusable closed port.
When `retired?` is true, construct a fresh port
to reconnect.

Separate ports may be used concurrently. On POSIX a shared port permits one reader and one
writer at the same time. On Windows, serialize reads and
writes because they update shared timeout settings without locking.
The wrapper does no locking. Coordinate access across threads and fibers,
including across yields in a block.

- Reads include input queue checks and input-only discards. Writes include
  output queue checks, drain and output-only discards.
- Serialize all other operations with respect to both sides, including open,
  close, configuration, signals and discarding both buffers.
  Wait for active I/O to finish before closing. Use finite timeouts if a
  worker needs to stop on request.

For repeated reads, reuse a writable buffer. An allocating read returns a
slice that can retain the entire requested allocation even after a short
read. Copy just the received bytes if you need to keep them independently.

### Errors

Rescue `SerialPort::Failure` to handle port errors and expired deadlines without catching unrelated I/O or argument errors.

- Rescue `::ArgumentError` for invalid wrapper inputs such as a nonpositive
  timeout, a read-only destination or an invalid buffer selection.
- Rescue `SerialPort::DeadlineExceededError` (an `IO::TimeoutError`) when the
  shared budget expires before the next operation. Its `duration` and `elapsed`
  are fixed at the time expiration was detected. It carries no transfer progress.
- Rescue `SerialPort::Error` for port state and native errors, or a specific subclass:
  - `SerialPort::InvalidStateError` for a scoped open on an open port or
    conflicting break operations. Its subclasses include `ClosedError` for
    unusable connections and `ConfigurationConflictError` for
    conflicting writes during snapshot editing.
  - `SerialPort::UnsupportedOperationError` for operations the wrapper
    disallows, such as using a descriptor outside FD_SETSIZE for blocking I/O.
  - `SerialPort::NativeError` for libserialport failures, including
    `SerialPort::InvalidArgumentError`. Inspect `return_code` for the native
    result and `os_error_code` on `SerialPort::OSError` for the OS error.

## Development

The `serialport` log source reports cleanup failures while another exception
is in flight.

Run `crystal spec` with Crystal 1.19.0 and the latest supported 1.x version.

## Contributing

1. Fork it ( https://github.com/sija/serialport.cr/fork )
2. Create your feature branch (git checkout -b my-new-feature)
3. Commit your changes (git commit -am 'Add some feature')
4. Push to the branch (git push origin my-new-feature)
5. Create a new Pull Request

## Contributors

- [@Sija](https://github.com/Sija) Sijawusz Pur Rahnama - creator, maintainer
