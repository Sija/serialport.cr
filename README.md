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
    github: Sija/serialport.cr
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
| Exchange a single byte | `read_byte`, `read_byte?`, `write_byte`, `write_byte?` |
| Try a single byte immediately | `read_byte_nonblock`, `write_byte_nonblock` |
| Exchange fixed-width numbers with explicit byte order | `read_bytes`, `read_bytes?`, `write_bytes`, `write_bytes?` |
| Require an exact transfer | `read_fully`, `write_fully` |
| Allow an exact transfer to time out without progress | `read_fully?`, `write_fully?` |
| Accept a partial write | `write_up_to`, `write_nonblock` |
| Wait for transmission or discard queued bytes | `drain`, `discard` |
| Wait on one port or several | `Port#wait`, `EventSet` |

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
twice. On unpatched 0.1.2, failed lock attempts can leak descriptors.
For applications that retry opens, apply the [failed-open patch](patches/0.1.2-failed-open.patch)
with `git apply` in the 0.1.2 source tree before building the library.
The wrapper cannot safely close an unowned handle after a failed open.

When the OS reports a baud rate of zero at open, 0.1.2 substitutes 9600.
Set the baud rate explicitly if your protocol requires a particular speed.

`port.readable?` and `port.writable?` report the access mode requested
when opening the port. Both return `false` when closed. They do not check
whether the device is still connected, whether data or output space is
available, or whether the OS will accept the next operation.

Nonempty reads, input queue operations and RX waits require read access.
Nonempty writes, output queue operations (including `drain`) and TX waits
require write access. This also applies to `EventSet#add`. Selecting both
directions requires `:read_write`; either mode permits an error-only wait.
An incompatible operation raises `SerialPort::InvalidStateError` before I/O.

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
| Inspect current device settings as values | `port.read_settings` |
| Get an editable device snapshot | `port.read_config` |
| Apply a reusable configuration | `port.apply_config(settings)` |
| Change independent settings without reading a snapshot | `port.update_config` |
| Edit a fresh device snapshot and apply it | `port.configure` |
| Change settings temporarily | `port.with_config` |
| Derive a copy, optionally clearing fields with `nil` | `config.with` |
| Combine configurations, ignoring unspecified fields | `config.merge` |

Use `data_bits` from 5 through 8 and `stop_bits` of 1 or 2. Other counts
raise `ArgumentError` before reaching the driver. A device may impose
further restrictions on combinations of settings.

`port.read_settings` returns the same named tuple as
`port.read_config.to_named_tuple`, but extracts each field once and releases
the native snapshot immediately. For example, `port.read_settings[:baud_rate]`
returns the current speed if known. Use `SerialPort::Port::Config::Settings`
to type a stored snapshot or a method parameter.

Both operations preserve unspecified fields as `nil`. If a device reports
a value the shard cannot represent, both raise `SerialPort::UnsupportedOperationError`
with the field name rather than returning a snapshot that cannot be copied.
This also applies to `configure` and `with_config` when they read a snapshot.

Passing a reusable `Config` as `settings` never modifies it. The block forms
differ in what they yield and whether they restore the previous settings.

If you subclass `Port::Config`, keep getters consistent with the native
settings. `apply_config` submits the native configuration directly, while
`configure` and `with_config` read the override values through getters.
Set defaults in the constructor or use `with` or `merge` instead of
returning computed defaults from getters.

| Operation | Snapshot reads | Writes | Block receives | On scope exit |
| --- | ---: | --- | --- | --- |
| `read_config`, `read_settings` | 1 | None | — | — |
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

For POSIX RTS/CTS, apply the [handshake patch](patches/termiox-handshake.patch)
to libserialport 0.1.1 or 0.1.2. Both versions can otherwise report success
without changing the terminal's hardware flow control. The patch also preserves
omitted RTS/CTS and DTR/DSR settings on Linux builds with `termiox`. Without
`termiox`, enable or disable RTS and CTS flow control together.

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
  connection.read_byte(timeout: 1.second)
end
```

You can also pass a reusable configuration. Only specified fields override
the current settings, and the configuration itself stays unchanged:

```crystal
slow = SerialPort::Port::Config.new(baud_rate: 9600)
port.with_config(slow, flow_control: :none) { |connection| connection.write_byte(0x55_u8) }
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
| `EventSet.open` | New event set | Close the set, not its ports |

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

Breaks are device controls, not byte transfers. The shard permits them in
any open mode, subject to driver support. Each manual `start_break` or
`end_break` reaches the device even if the tracked state already matches.
Requests do not nest: one successful `end_break` clears the tracked state.

Do not nest scoped breaks or manually start or end one inside a scoped
break. Serialize access to the port while the scope is active, including
while the fiber sleeps.

### Reading and writing

For one-byte commands, `port.write_byte(0x06_u8, timeout: 1.second)` and
`port.read_byte(timeout: 1.second)` require an exact transfer. To try once
without waiting, use `read_byte_nonblock` (`nil` if no byte is available)
or `write_byte_nonblock` (`false` if the byte was not accepted). A zero
byte is valid data.

The optional methods below wait for a complete transfer. A finite timeout
returns `nil` or `false` **only if no bytes were transferred**.

| Method | Success | Timeout without progress | Partial timeout |
| --- | --- | --- | --- |
| `read_fully?(count)` | `Bytes` | `nil` | Raises with received prefix |
| `read_fully?(buffer)` | Byte count | `nil` | Raises with progress in the buffer |
| `write_fully?` | `true` | `false` | Raises with accepted count |
| `read_byte?` | `UInt8` | `nil` | Not applicable |
| `read_bytes?` | Decoded number | `nil` | Raises with received prefix |
| `write_byte?` | `true` | `false` | Not applicable |
| `write_bytes?` | `true` | `false` | Raises with accepted count |

A partial timeout raises `SerialPort::TransferTimeoutError`. Without a
timeout these methods wait indefinitely and raise
`SerialPort::IncompleteTransferError` on a short transfer. Native errors
always propagate. A successful write means acceptance, not transmission.

On POSIX, stock libserialport can spin after a disconnect, even in a loop
that calls `wait` before `read_nonblock`. With the disconnected-read patch,
blocking and nonblocking reads raise `SerialPort::OSError` (`EIO`) on a
confirmed hangup with no progress. If a blocking read already received
bytes, the native call returns that prefix without reporting why it
stopped. A short exact read therefore raises `TransferTimeoutError` with
a timeout or `IncompleteTransferError` without one.

```crystal
format = IO::ByteFormat::LittleEndian
unless port.write_bytes?(42_u16, format, timeout: 100.milliseconds)
  Log.warn { "No bytes of the record ID were accepted" }
end
```

`port.read_available(max: 4096)` takes a snapshot of the input queue size,
then reads at most that many bytes without waiting, capped at 4096 bytes.
Omit `max` to use the full queue size. The result can be shorter, including
an empty slice. A zero limit skips I/O; a negative limit is invalid.
An empty queue skips the read, so `read_available` cannot reliably detect
a disconnect. Use `read_nonblock` with a nonempty buffer after a wait.

On Windows, use patched 0.1.2 for accurate transfer counts, including
when the driver completes a short read or write immediately. Stock
nonblocking reads can return while the driver still has access to the
destination buffer. The patch requests only immediately available data
and waits for the driver to finish using the buffer before returning.

If restarting the Windows receive wait fails after a read transfers data,
patched 0.1.2 returns the bytes first. The next nonempty read, input queue
check (`bytes_available` or `read_available`), or input discard (`:input` or
`:both`) reports the original OS error once, before changing the queue.
If no bytes were read, the error is immediate. Reopening the port clears
any deferred error.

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
| `read_bytes` | Complete number or timeout | Raises | Raises with received prefix |
| `read_fully` | Full request or timeout | Raises | Raises with progress |
| `read_fully?` | Full request or timeout | `nil` | Raises with progress |

These read timeouts raise `SerialPort::TransferTimeoutError` where indicated.
By contrast, an expired `deadline.remaining` raises
`SerialPort::DeadlineExceededError` before the read starts.

If the port might be busy or the device might not reply, use the optional
forms. Neither retries, and both raise on a partial transfer:

```crystal
if port.write_fully?("PING", timeout: 100.milliseconds)
  if reply = port.read_fully?(4, timeout: 1.second)
    STDOUT.write(reply)
  end
end
```

`write_up_to` waits for the OS to accept all bytes or a timeout.
`write_nonblock` returns immediately. Both return the accepted byte count.
A full output buffer returns `0` from `write_nonblock` (`false` from
`write_byte_nonblock`), including on POSIX with libserialport 0.1.1.
Check for partial transfers. Use `bytes_available` and `bytes_to_write` to
inspect the input and output queue sizes.

On Windows, stock libserialport 0.1.2 can wait indefinitely for an earlier
asynchronous write even when the new write has a timeout. Patched 0.1.2
counts that wait against the new write's timeout without cancelling the
earlier write. If setup reduces the remaining timeout, the library adjusts
the driver setting once. Driver latency can still delay completion.

If an asynchronous write fails or completes short, the first operation
that checks its completion reports the failure. This can be a nonempty
write, `drain`, or a configuration change. Closing the port or discarding
output intentionally discards the pending result instead.

For exact transfers, `port.read_fully(16)` returns 16 bytes, while
`port.read_fully(buffer)` and `port.write_fully(data)` return the full byte
count on success. Each makes at most one blocking call.
A short transfer raises without retrying. Rescue `SerialPort::TransferFailure`
to inspect progress for both timeouts and incomplete indefinite transfers.
Use `error.read?` or `error.write?` to identify the operation. `transferred`,
`expected` and `remaining` count bytes, not characters. Received bytes remain in the
buffer, and writes may have partially succeeded. When the port owns the
destination (allocating or typed reads), `error.partial`
contains just the received bytes. It is empty if nothing arrived, including
on a single-byte timeout. For writes and reads into caller-provided buffers,
it is `nil`. Use `error.progress?` to check whether any bytes were transferred.

Use a byte slice, not a character index, to identify the unaccepted suffix
of a timed-out write. A timeout can occur in the middle of a UTF-8 character:

```crystal
payload = "café".to_slice
begin
  port.write_fully(payload, timeout: 1.second)
rescue error : SerialPort::TransferTimeoutError
  remaining = payload[error.transferred..]
  Log.warn { "Accepted #{error.transferred} bytes; #{remaining.size} remain" }
  raise error
end
```

Accepted bytes may already have been transmitted. Resending the entire
payload can duplicate data. Retry only if the protocol permits it, and
choose a new timeout or use the time left before your original deadline.

Call `port.drain` to wait for physical transmission. It has no timeout and
does not confirm receipt. **`discard` drops queued data.** Explicitly select
`port.discard(:input)`, `port.discard(:output)` or `port.discard(:both)`.
On Windows with patched libserialport 0.1.2, discarding output cancels a
pending write before clearing the queue. Closing cancels pending writes
and receive waits.
Both operations wait for the driver to release the affected buffers and
can block. Call `drain` before closing if pending data must be transmitted.

Zero-length transfers have no data to move, so they skip I/O and do not
require an open port. Explicit timeouts are still validated first.
Configuration changes always check that the connection is open and permits
configuration, even when there is nothing to write.

| Request on a closed port | Result |
| --- | --- |
| `read_fully(0)`, `read_available(max: 0)` | Empty slice |
| `read_nonblock(Bytes.empty)`, `write_fully("")` | `0` |
| `read_fully?(0)` | Empty slice |
| `read_fully?(Bytes.empty)` | `0` |
| `write_fully?("")` | `true` |
| `read_fully(0, Time::Span::ZERO)` | `ArgumentError` |
| `apply_config(empty_config)`, `update_config`, `configure` | `SerialPort::ClosedError` |

Blocking reads and writes take a `Time::Span?` timeout. Omitting it or
passing `nil` waits indefinitely.
Positive durations round up to whole milliseconds. Nonpositive durations and
values above the operation's limit raise `ArgumentError`. Reads and writes that
wait for a byte count accept up to `SerialPort::MAX_TRANSFER_TIMEOUT`
(`UInt32::MAX.milliseconds`). For `read_some` and event waits, use
`SerialPort::MAX_READINESS_TIMEOUT`, which is one millisecond shorter on
Windows and identical elsewhere. For example, cap a long wait with
`deadline.remaining(max: SerialPort::MAX_READINESS_TIMEOUT)`.

On POSIX, blocking reads and writes require a descriptor below
`FD_SETSIZE` because the native library uses `select`. Higher descriptors
raise `SerialPort::UnsupportedOperationError`; use event waits and
nonblocking I/O instead.

Blocking calls occupy the calling thread. Use the nonblocking methods when
other fibers need to run on that thread.

### Binary protocols

`read_bytes` and `write_bytes` transfer one fixed-width number exactly. Both
require an explicit `IO::ByteFormat`. Supported types are signed and unsigned
8-, 16-, 32-, 64- and 128-bit integers, plus `Float32` and `Float64`.
The type of the value determines the number of bytes written. Unsuffixed
`1` is an `Int32` and `1.0` is a `Float64`. Match the suffix to the protocol:

```crystal
format = IO::ByteFormat::BigEndian
port.write_bytes(1, format)       # 4 bytes
port.write_bytes(1_u8, format)    # 1 byte
port.write_bytes(1_u16, format)   # 2 bytes
port.write_bytes(1.0, format)     # 8 bytes
port.write_bytes(1.0_f32, format) # 4 bytes
```

Custom byte formats borrow the byte slice only for the duration of
`encode` or `decode`. Copy it before retaining it. A decoder must return
the requested type. Returning `nil` or another type raises `ArgumentError`
after consuming the bytes; it does not signal a timeout. Exceptions raised
by the codec propagate unchanged.

Typed writes validate
the timeout and write access before encoding. If the encoder closes or
replaces the connection, the write raises `SerialPort::ClosedError` without
sending the encoded bytes.

Allocating reads accept any integer width for byte counts and for
`read_available(max:)`. Values outside `0..Int32::MAX` raise `ArgumentError`.
Use a smaller protocol-specific limit before allocating from a wire length.

For example, suppose a device accepts a one-byte command followed by a
little-endian 16-bit record ID. Its reply starts with a little-endian 32-bit
payload length. Check that length before allocating the payload:

```crystal
SerialPort::Port.open("/dev/ttyUSB0") do |port|
  port.configure(baud_rate: 115200, data_bits: 8, parity: :none,
    stop_bits: 1, flow_control: :none)

  format = IO::ByteFormat::LittleEndian
  port.write_byte(0x01_u8, timeout: 1.second)
  port.write_bytes(42_u16, format, timeout: 1.second)

  length = port.read_bytes(UInt32, format, timeout: 1.second)
  raise "Unexpected frame size: #{length}" if length > 4096
  payload = port.read_fully(length, timeout: 1.second)
  STDOUT.write(payload)
end
```

Each transfer has its own one-second timeout, not a shared deadline for
the exchange. A short typed read raises before decoding. Its `partial`
contains the bytes received in wire order, not a decoded number.

If a missing reply is expected, use `read_bytes?`. It returns `nil` only
when a finite timeout expires **before the first byte**. For a two-byte
value, receiving just one byte still raises `SerialPort::TransferTimeoutError`
with that byte in `partial`. A short indefinite read raises
`SerialPort::IncompleteTransferError`, and native errors still propagate.

```crystal
if id = port.read_bytes?(UInt16, IO::ByteFormat::LittleEndian, timeout: 500.milliseconds)
  puts "Received record #{id}"
end
```

#### Structured packets

Use `IO::Memory` to encode several fields before sending them. This gives
the entire packet one write timeout and one byte count on failure. In this
example the reply is a fixed six-byte record: a 16-bit ID and a 32-bit float.

```crystal
format = IO::ByteFormat::LittleEndian
packet = IO::Memory.new
packet.write_byte(0x02_u8)
packet.write_bytes(42_u16, format)
packet.write_bytes(1.25_f32, format)
port.write_fully(packet.to_slice, timeout: 1.second)

response = IO::Memory.new(port.read_fully(6, timeout: 1.second))
id = response.read_bytes(UInt16, format)
value = response.read_bytes(Float32, format)
```

A single write does not guarantee atomic delivery. The receiver still
needs to identify packet boundaries according to the protocol.

#### Sharing a deadline

Use `SerialPort::Deadline` to share a positive time budget across transfers.
It measures elapsed time with a monotonic clock. Read `remaining` before
each operation to get a positive `Time::Span` or raise
`SerialPort::DeadlineExceededError` before starting I/O. Pass a positive
`max:` to limit an individual operation without extending the shared budget.
Both `remaining` and `remaining?` accept `max: nil` for no additional limit.
The shared deadline still applies. Here the length field has a 100 ms limit
within the one-second exchange:

```crystal
format = IO::ByteFormat::LittleEndian
deadline = SerialPort::Deadline.new(1.second)

port.write_byte(0x01_u8, timeout: deadline.remaining)
port.write_bytes(42_u16, format, timeout: deadline.remaining)
length = port.read_bytes(UInt32, format, timeout: deadline.remaining(max: 100.milliseconds))
raise "Unexpected frame size: #{length}" if length > 4096
payload = port.read_fully(length, timeout: deadline.remaining)
```

`duration` reports the original budget. `elapsed` keeps increasing after
expiration. Inspecting a deadline shows the budget and either the remaining
time or `expired=true`.

To skip an operation when the budget has run out, check the result of
`remaining?` first. Like `remaining`, it accepts a positive `max:` limit:

```crystal
if timeout = deadline.remaining?(max: 100.milliseconds)
  port.read_byte?(timeout: timeout)
end
```

**Never pass `remaining?` directly as a timeout:** it returns `nil` on
expiration, which requests an indefinite wait.

Each operation still enforces its native timeout range. A deadline is not
a hard real-time limit: timeouts round up to milliseconds and scheduling
can delay completion. Rescue `IO::TimeoutError` to handle both deadline
expiration and transfer timeouts.

### Waiting for events

Use `port.wait(:rx_ready, timeout: 1.second)` before `port.read_nonblock(buffer)`
to avoid repeatedly polling an idle port. You can also wait for `:tx_ready` or
combine flags with `SerialPort::Event.flags(RxReady, Error)`.
The native wait blocks the calling thread and returns on either an event or
a timeout. Always check the subsequent operation’s result. A `nil` timeout
waits indefinitely. On Windows, receive and error events share a handle,
so either event can wake a receive wait. Windows allows 64 wait handles
per set. Each port uses one handle for receive and/or error and another
for transmit if requested. Exceeding the limit raises `ArgumentError`
without changing the set.

On POSIX, `port.wait` and `events.wait` use `poll` and retry after signal
interruptions. Indefinite waits keep waiting for an event. Finite waits
use a monotonic deadline and round the remaining time up to the next
millisecond. The polling budget starts after registration checks and
descriptor preparation. An invalid descriptor raises `SerialPort::OSError`
rather than waking the caller repeatedly. Both forms block the calling thread.

On POSIX, use `wait_result` to distinguish a timeout from observed events:

```crystal
buffer = Bytes.new(1024)
status = port.wait_result(:rx_ready, timeout: 1.second)
puts "Timed out" if status.timeout?
if status.rx_ready?
  port.read_nonblock(buffer) { |bytes| STDOUT.write(bytes) }
end
puts "Peer disconnected" if status.hangup?
puts "Device error" if status.error?
```

`:error` alone is not a portable disconnect monitor. On some systems a
hangup does not wake an error-only wait, so an indefinite wait can block
after the peer disconnects. Include `:rx_ready` when monitoring input.

`SerialPort::WaitStatus` flags can overlap. A hangup or error can be
reported even if not requested. Drain any remaining readable input before
closing a disconnected port. Readiness is a snapshot, not a guarantee.

`events.wait_result(timeout)` returns a new identity-keyed hash from ports
to observed statuses in registration order. Only ports with events appear;
an empty hash means timeout. Both forms of `wait_result` raise
`SerialPort::UnsupportedOperationError` on non-POSIX platforms. Use `wait`
for portable code.

For repeated POSIX waits, reuse an identity-keyed hash rather than allocating
a new one on every call:

```crystal
ready = Hash(SerialPort::Port, SerialPort::WaitStatus).new.compare_by_identity
10.times do
  events.wait_result_into(ready, timeout: 100.milliseconds)
  ready.each { |device, status| puts "#{device.name}: #{status}" }
end
```

`wait_result_into` returns the same hash. Validation errors leave it unchanged;
timeouts and polling errors leave it empty. Do not share the hash during a wait.
Nested waits or registrations from destination callbacks raise `InvalidStateError`.
Use `wait_result` instead if earlier snapshots must remain independent.

For repeated waits, register one or more open ports once. The set retains
each port until the set closes. Combine flags in one registration per port.
During registration, nested additions and waits raise `InvalidStateError`.
The new registration is visible only after setup succeeds.

```crystal
SerialPort::EventSet.open(port, :rx_ready) do |events|
  buffer = Bytes.new(1024)
  10.times do
    events.wait(100.milliseconds)
    events.each_port(:rx_ready) do |device|
      device.read_nonblock(buffer) { |bytes| STDOUT.write(bytes) }
    end
  end
end
```

Use `EventSet.open` without arguments to start with an empty set.
Chain registrations with `events.add(sensor, :rx_ready).add(controller, :rx_ready)`.
Use `size`, `empty?`, `includes?(port)` and `events_for(port)` to inspect
registrations, not readiness. Use `events.includes?(port, :rx_ready)` to check a
specific flag. A combined mask matches only if all requested flags are
registered. A closed set reports no registrations.
`events[port]?` returns the registered mask or `nil`; `events[port]` raises
`KeyError` if the port is absent. Use `events.fetch(port, :none)` for a
default mask or `events.fetch(port, nil)` for the same result as `events[port]?`.
Use `events.fetch(port, fallback: false)` for an arbitrary eager fallback.
A positional `:none` becomes an event mask; `fallback: :none` stays a symbol.
Use `events.fetch(port) { |missing| ... }` to compute a fallback only when the
port is absent or the set is closed. Stale registrations raise
`SerialPort::ClosedError` instead of using any fallback.

Each registration query, including `size` and `empty?`, checks every registered
connection (O(n)). Use `each_registration` to visit ports and masks together,
or `each_port` for just the ports. Both visit registrations in insertion order.
`each_port(:rx_ready)` selects ports **registered** for input, not necessarily
ports with data ready. A combined filter requires all requested flags.
Ports added inside the block are not visited until the next iteration.
Closing the set stops iteration.

For repeated queries, take a snapshot with `events.ports`,
`events.ports(:rx_ready)` or `events.to_h`. The arrays and the identity-keyed
hash of ports to masks retain the original port objects in registration order.
Later changes to the set do not change these collections. The ports themselves
can still close or reopen, so a snapshot is not a readiness or lifetime check.

For iterator operations, use `events.ports.each` or `events.to_h.each`.
These iterate over an array or hash built up front, not the live event set.
For example, the iterator can outlive the set that supplied its registrations:

```crystal
registrations = SerialPort::EventSet.open do |events|
  events.add(port, :rx_ready)
  events.to_h.each
end
first_input = registrations.find { |_, mask| mask.rx_ready? }
pp first_input
```

With multiple ports, check each one after the wait. Serialize access to
the set and coordinate with every registered port. Close the set before
closing any port. A closed or reopened port invalidates the registration
even if the OS reuses its handle. The next query, add or wait closes the stale set
and raises `SerialPort::ClosedError`. A native registration failure also
closes the set. Sets cannot be duplicated.

### Ownership and concurrency

Each port owns its native descriptor. `port.dup` creates an independent closed
port for the same device. Use `SerialPort::Port.copy_from(ptr)` to copy a
borrowed native descriptor without taking ownership of it. Discovery and
`copy_from` return base ports by default, even on a subclass. Override
`copy_from` to customize how a subclass constructs discovered ports.
`config.dup`
copies all settings. These copies represent the device or its settings,
not subclass-specific state: `dup` returns a base `Port` or `Port::Config`.
The same applies to the new configurations returned by `with` and `merge`.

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

Separate ports may be used concurrently. On POSIX and with patched
libserialport 0.1.2 on Windows, a shared port permits one reader and one
writer at the same time. On stock Windows builds, serialize reads and
writes because they update shared timeout settings without locking.
The wrapper does no locking. Coordinate access across threads and fibers,
including across yields in a block.

- Reads include input queue checks and input-only discards. Writes include
  output queue checks, drain and output-only discards.
- Register events with exclusive access. Serialize all operations on the
  same event set, including waits: polling updates its descriptor storage.
  For each port, a pre-registered `EventSet#wait`, `EventSet#wait_result` or
  `EventSet#wait_result_into` with RX-only or TX-only events counts as a
  read or write respectively.
  Serialize `Port#wait` and `Port#wait_result` with other port operations.
  On POSIX they poll the borrowed descriptor directly. On Windows,
  `Port#wait` registers events on each call.
- Serialize all other operations with respect to both sides, including open,
  close, configuration, signals, combined waits and discarding both buffers.
  Wait for active I/O to finish before closing. Use finite timeouts if a
  worker needs to stop on request.

Coordinate buffer access separately, even across different ports. Until a
transfer finishes, keep its storage alive, give a read exclusive access to
its destination, and do not modify a write's source. These rules also apply
to overlapping slices of the same storage.

For repeated reads, reuse a writable buffer. An allocating read that receives
no bytes returns `Bytes.empty`. A nonempty short read can retain the entire
requested allocation. Copy just the received bytes to keep them independently.

### Errors

Rescue `SerialPort::Failure` to handle port errors, short exact transfers
and expired deadlines without catching unrelated I/O or argument errors.

- Rescue `::ArgumentError` for invalid wrapper inputs such as a nonpositive
  timeout, a read-only destination or an empty event mask.
- Rescue `SerialPort::DeadlineExceededError` (an `IO::TimeoutError`) when the
  shared budget expires before the next operation. Its `duration` and `elapsed`
  are fixed at the time expiration was detected. It carries no transfer progress.
- Rescue `SerialPort::TransferFailure` for short exact transfers:
  - `SerialPort::TransferTimeoutError` (an `IO::TimeoutError`) for a timeout.
  - `SerialPort::IncompleteTransferError` (an `IO::Error`) for an unexpected
    short count without a timeout.
- Rescue `SerialPort::Error` for port state and native errors, or a specific subclass:
  - `SerialPort::InvalidStateError` for incompatible access modes, a scoped
    open on an open port or conflicting break operations. Its subclasses
    include `ClosedError` for
    unusable connections or event sets and `ConfigurationConflictError` for
    conflicting writes during snapshot editing.
  - `SerialPort::UnsupportedOperationError` for operations the wrapper
    disallows, such as duplicating an event set.
  - `SerialPort::NativeError` for libserialport failures, including
    `SerialPort::InvalidArgumentError`. Inspect `return_code` for the native
    result and `os_error_code` on `SerialPort::OSError` for the OS error.

## Development

The `serialport` log source reports cleanup failures while another exception
is in flight.

Run `crystal spec` with Crystal 1.19.0 and the latest supported 1.x version.
The loopback tests require a dedicated serial port with
TX connected to RX. They change the port settings, discard queued data and write
test bytes. To include them, run `SERIALPORT_LOOPBACK=/dev/ttyUSB0 crystal spec`.
The macOS pseudo-terminal tests and Unix pipe event tests need no hardware.

## Contributing

1. Fork it (<https://github.com/Sija/serialport.cr/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Contributors

- [@Sija](https://github.com/Sija) Sijawusz Pur Rahnama - creator, maintainer
