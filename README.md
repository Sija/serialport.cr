# serialport.cr [![CI](https://github.com/Sija/serialport.cr/actions/workflows/ci.yml/badge.svg)](https://github.com/Sija/serialport.cr/actions/workflows/ci.yml) [![Releases](https://img.shields.io/github/release/Sija/serialport.cr.svg)](https://github.com/Sija/serialport.cr/releases) [![License](https://img.shields.io/github/license/Sija/serialport.cr.svg)](https://github.com/Sija/serialport.cr/blob/master/LICENSE)

Find serial ports, configure a device, and exchange bytes from Crystal using
[libserialport](https://sigrok.org/wiki/Libserialport).

**Start here:** [Install](#installation) → [Find your port](#find-your-port) → [Read your first bytes](#read-your-first-bytes)

| I want to… | Go to |
| --- | --- |
| Choose a device or check its access mode | [Open a port](#open-a-port) |
| Set the baud rate or temporarily change settings | [Configure a port](#configure-a-port) |
| Send a command or receive a packet | [Read and write](#read-and-write) · [Binary data](#binary-data) |
| Limit a sequence of operations or wait on several ports | [Share a deadline](#share-a-deadline) · [Wait for events](#wait-for-events) |
| Check control lines or recover from a failure | [Signals and breaks](#signals-and-breaks) · [Handle errors](#handle-errors) |

[Ownership and concurrency](#ownership-and-concurrency) · [Development](#development) · [Contributing](#contributing)

## Installation

Use Crystal 1.19.0 or later in the 1.x series. The [shard manifest](shard.yml)
requires libserialport `~> 0.1.1`.

> [!IMPORTANT]
> This README describes the development version. The dependency below
> does not pin this revision. If your installed shard lacks `read_settings`,
> use `port.read_config.to_named_tuple`. If the result APIs are unavailable,
> use `port.wait` followed by a nonblocking read. Unlike `wait_result`,
> `wait` does not distinguish an event from a timeout.

**1. Install the native library** for your system.

| System | Command |
| --- | --- |
| macOS | `brew install libserialport` |
| Debian or Ubuntu | `sudo apt-get install libserialport-dev` |

**2. Add the shard** to your application's `shard.yml`:

```yaml
dependencies:
  serialport:
    github: Sija/serialport.cr
```

**3. Install the dependencies** from your project directory:

```sh
shards install
```

> [!NOTE]
> `SerialPort::VERSION` identifies the shard. `SerialPort.lib_version` reports
> the native library's version string. Both libserialport 0.1.1 and 0.1.2
> can report `0.1.1`, so don't use that string to detect features.

> [!WARNING]
> On POSIX, unpatched libserialport 0.1.2 leaks a file descriptor when
> `flock` fails to acquire an exclusive lock during open. The shard never
> takes ownership of that descriptor, so it cannot safely close it.
> Avoid retrying in a loop: each failed lock attempt leaks another descriptor.

## Find your port

Save this as `ports.cr`. It lists device names without opening any ports.

```crystal
require "serialport"

SerialPort::Port.each_name do |name|
  puts name
end
```

```sh
crystal run ports.cr
```

Use the name of **your device** in the next example. If the list is empty,
no ports were found during this scan.

## Read your first bytes

Save this as `read.cr`. Replace `/dev/ttyUSB0` and the serial settings with
the values your device uses. This example listens for input; it sends no command.

```crystal
require "serialport"

SerialPort::Port.open("/dev/ttyUSB0") do |port|
  port.configure(
    baud_rate: 115200,
    data_bits: 8,
    parity: :none,
    stop_bits: 1,
    flow_control: :none,
  )
  bytes = port.read_some(1024, timeout: 500.milliseconds)
  if bytes.empty?
    puts "No data received within 500 ms"
  else
    puts bytes.hexstring
  end
end
```

```sh
crystal run read.cr
```

`read_some` waits for **at least one byte**, not all 1,024. The example
prints the bytes in hexadecimal. The block closes the port even if an error occurs.

> [!TIP]
> Later examples use `port` for an open connection. Put those snippets
> inside the block above, replacing the read. Run examples that open
> their own device separately. Keep `require "serialport"` at the top.

## Open a port

Pass a device name as a `String` or `Path`. Choose the mode when you open it:

```crystal
SerialPort::Port.open(Path["/dev", "ttyUSB0"], :read) do |device|
  puts device.name
  puts device.readable?
end
```

| Mode | Allowed transfers and waits |
| --- | --- |
| `:read` | Read bytes, inspect or discard input, wait for RX |
| `:write` | Write bytes, inspect or discard output, drain, wait for TX |
| `:read_write` (default) | Both directions, including combined waits |

> [!IMPORTANT]
> `readable?` and `writable?` tell you **which operations are allowed**, not
> whether data or space is available. An incompatible nonempty transfer raises
> `SerialPort::InvalidStateError`. For readiness, [wait for events](#wait-for-events).

<details>
<summary>Choose a device by USB metadata</summary>

`SerialPort::Port.each` yields independent, closed ports. Use `SerialPort::Port.find`
to select one by transport or metadata before opening it. Missing metadata is `nil`.

```crystal
SerialPort::Port.each do |device|
  next unless device.transport.usb?
  puts "#{device.name}: #{device.usb_ids} (serial: #{device.usb_serial_number})"
end
```

- `usb_ids` contains `vendor_id` and `product_id`; `usb_location` contains `bus` and `address`.
- For other transports, check `transport.bluetooth?` or `transport.native?`.
  Use `bluetooth_address` for the Bluetooth address.
- Each enumeration gets a fresh list. Use `SerialPort::Port.names` for an array of names
  or `SerialPort::Port.to_a` for a snapshot of ports. Devices can disappear before you open them.

</details>

<details>
<summary>Manage the connection yourself</summary>

`SerialPort::Port.new` looks up the device without opening it. Lookup can fail before
`open`, and the reported name may differ from the path you supplied.

```crystal
device = SerialPort::Port.new("/dev/ttyUSB0")
device.open(:read)
begin
  puts device.mode
ensure
  device.close
end
```

- Without a block, `SerialPort::Port.open` returns an open port. You own the close.
- Calling `device.open(mode)` on an open device returns `false` and keeps the
  original mode. Close and reopen it to change modes.
- The block form rejects an already-open port. If you close and reopen it
  inside the block, you must close the replacement connection yourself.
- After closing, `mode` is `nil`. Check `reopenable?` before reusing a port.
  A failed close makes `retired?` true. Create a new port instead of retrying
  the close. See [cleanup errors](#handle-errors).

</details>

## Configure a port

| Task | Use | What happens |
| --- | --- | --- |
| Inspect settings | `read_settings` or `read_config` | Read values or an editable snapshot. |
| Change specific fields | `update_config` | Write only those fields, without a snapshot read. |
| Edit current settings | `configure` | Read a snapshot, apply overrides, then write the result. |
| Change settings temporarily | `with_config` | Save the current settings and try to restore them on exit. |
| Reuse settings | `apply_config` | Write the specified fields of a `Config` without a snapshot read. |

> [!NOTE]
> Use 5–8 data bits and 1 or 2 stop bits. The shard rejects invalid counts
> and enum values with `ArgumentError`. Your device may impose further limits.

### Check the current settings

```crystal
values = port.read_settings

puts "Baud rate: #{values[:baud_rate] || "unspecified"}"
puts "Parity: #{values[:parity] || "unspecified"}"
```

`read_settings` returns an independent named tuple of type
`SerialPort::Port::Config::Settings`, with `nil` for unspecified fields.
It releases its native snapshot before returning.

> [!TIP]
> Use `snapshot = port.read_config` for an editable snapshot. Changes stay
> local until you write them with `port.apply_config(snapshot)`.

<details>
<summary>Inspect, compare and reuse snapshots</summary>

```crystal
snapshot = port.read_config

unless snapshot.matches?(baud_rate: 115200, parity: :none)
  raise "Unexpected serial port configuration"
end
```

- `matches?` checks only specified expectations (keywords or another configuration).
- `same_settings?(other)` compares all fields, including unspecified values.
- `snapshot.to_named_tuple` returns values that can be passed to `port.update_config(**values)`.
- Use `snapshot.to_h.compact` to get a hash containing only specified settings.

Both read methods reject unsupported device settings with
`SerialPort::UnsupportedOperationError`. This also applies when `configure`
or `with_config` reads a snapshot. Applying an older snapshot can overwrite
changes made since it was read.

</details>

### Change settings

To change just the baud rate, write that field directly:

```crystal
port.update_config(baud_rate: 115200)
```

To select a flow-control preset and adjust it before writing, edit the
snapshot that `configure` yields:

```crystal
port.configure(flow_control: :none) do |settings|
  settings.rts = :on
end
```

> [!WARNING]
> Inside `configure`, change settings on the yielded snapshot. A separate
> **configuration write** on the same connection raises
> `SerialPort::ConfigurationConflictError`. This guard does not block data transfers.

> [!WARNING]
> On POSIX, stock libserialport 0.1.1 and 0.1.2 can report success without
> changing RTS/CTS hardware flow control. After requesting a change, read
> both settings back from the port rather than checking the snapshot you edited.

The `:rts_cts` preset enables RTS/CTS and **disables XON/XOFF** software
flow control. If you need both, set `xon_xoff` inside the same `configure`
block, not as a keyword alongside `flow_control`. For example, to request
XON/XOFF in both directions:

```crystal
port.configure(flow_control: :rts_cts) do |settings|
  settings.xon_xoff = :in_out
end

unless port.read_config.matches?(rts: :flow_control, cts: :flow_control, xon_xoff: :in_out)
  raise "Could not confirm both RTS/CTS and XON/XOFF flow control"
end
```

<details>
<summary>How editing blocks and flow control work</summary>

- `configure` starts with the current device settings plus your overrides.
  It accepts `flow_control` presets.
- `update_config` starts with only the fields you supply. It accepts individual
  handshake settings, not presets. Nested configuration updates are allowed
  and take effect independently of the outer edit.

Both methods apply the yielded changes only when the block finishes normally.
If the connection changed, applying the edit raises `SerialPort::ClosedError`.
An empty `update_config` skips the write. With no overrides, preset or block,
`configure` skips both the read and the write.

For an immediate single-setting change, use a setter such as
`port.baud_rate = 9600` outside a `configure` block.

Do not combine a flow-control preset with individual `rts`, `cts`, `dtr`,
`dsr` or `xon_xoff` overrides in `configure` or `with_config`. Set
individual lines inside the `configure` block after selecting the preset.
Switching away from hardware handshaking depends on the existing RTS and DTR
settings; a partial configuration may leave those lines unchanged. Inspect the
five individual handshake fields to see the active settings.

A native failure can leave some settings applied. Read a fresh snapshot
before deciding how to recover.

</details>

### Make a temporary change

```crystal
reply = port.with_config(baud_rate: 9600) do |connection|
  connection.read_byte(timeout: 1.second)
end
```

`with_config` accepts the same overrides as `configure`, yields the open
port and returns the block result. Nested scopes restore the enclosing
settings. Without overrides, it skips the initial write but still attempts
to restore known settings on exit.

> [!IMPORTANT]
> Restoration is best effort, not a transaction. It runs even after a
> partially failed initial write, but cannot restore unspecified settings or
> a replacement connection. Serialize access throughout the scope.
> Restoration failures propagate when the operation itself succeeded.

<details>
<summary>Reuse settings across devices, copy configurations and resolve conflicts</summary>

```crystal
defaults = SerialPort::Port::Config.new(
  baud_rate: 9600, data_bits: 8, parity: :none, stop_bits: 1,
)
fast = defaults.with(baud_rate: 115200)
port.apply_config(fast)
```

`defaults` is unchanged. To overlay a reusable configuration on a fresh
device snapshot, pass it to `port.configure(fast)` instead.
Neither operation changes the supplied configuration.
The next two examples reuse `defaults` from above.

| Operation | Omitted fields | Explicit nil |
| --- | --- | --- |
| `SerialPort::Port::Config.new` | Unspecified | Unspecified |
| `config.with` | Copied | Clear in copy |
| `config.merge` | Copied | Ignore |
| `config.merge!` | Preserved | Ignore |

```crystal
defaults.with(parity: nil).parity  # => nil
defaults.merge(parity: nil).parity # => SerialPort::Parity::None
```

`with` and `merge` return independent copies. `merge!` modifies its receiver.
Both merge forms accept a configuration or keyword arguments. A resolver
runs only for fields specified on both sides:

```crystal
merged = defaults.merge(baud_rate: 4800, parity: :even) do |field, current, incoming|
  field == :baud_rate ? current : incoming
end
```

Return a value of the field's type or `nil` to clear it. Resolvers see snapshots
of their inputs. `merge!` validates every resolved field before writing. Exceptions, `break` and `return` abort these
writes, but cannot undo changes made directly by the resolver.

A completely unspecified configuration is `empty?`. Use `clear` to unset
all fields and reuse the object. Unsetting a field never resets the device.
When subclassing `Config`, keep getters consistent with native settings:
`apply_config` writes native values, while `configure` and `with_config`
read overrides through getters.

</details>

## Read and write

For a fixed-size exchange, use exact transfers:

```crystal
# Example protocol: send "PING" and receive a four-byte reply.
port.write_fully("PING", timeout: 100.milliseconds)
reply = port.read_fully(4, timeout: 1.second)
STDOUT.write(reply)
```

> [!IMPORTANT]
> On POSIX, waiting transfers and event waits suspend only the calling fiber,
> so other fibers keep running. On Windows they occupy the calling thread.
> Omitting the timeout (or passing `nil`) means there is no time limit.
> Zero or negative timeouts raise `ArgumentError`. Use a nonblocking method
> to try once without waiting.

### Choose a read method

Pass a byte count to get a new `Bytes` slice. Pass a writable `Bytes` buffer
to fill it in place and get the number of bytes read.

| Read method | Waits for | On timeout |
| --- | --- | --- |
| `read_nonblock` | Nothing | No timeout; returns what's available now |
| `read_available` | Nothing | No timeout; reads up to the observed queue size |
| `read_some` | At least one byte | Empty slice or zero |
| `read_up_to` | Requested byte count | Bytes received so far or their count |
| `read_fully` | Requested byte count | Raises `TransferTimeoutError` |
| `read_fully?` | Requested byte count | `nil` if nothing arrived; otherwise raises `TransferTimeoutError` |

Reuse a buffer for repeated reads. The block runs only when bytes arrive.

```crystal
buffer = Bytes.new(1024)

port.read_some(buffer, timeout: 500.milliseconds) do |bytes|
  STDOUT.write(bytes)
end
```

The block forms of `read_some`, `read_up_to`, `read_nonblock` and `read_available`
return the byte count. To keep the bytes, copy the slice with `bytes.dup`
before reusing the [buffer](#ownership-and-concurrency).

Use `port.read_available(max: 4096)` to limit the allocation to 4,096 bytes.
Without `max`, the method uses the observed queue size. If you pass a buffer,
it reads at most the buffer's capacity. The queue can shrink before the read,
so the result can be shorter than expected or empty.

### Choose a write method

Writes accept a `String` or `Bytes`.

| Write method | Success | On timeout |
| --- | --- | --- |
| `write_nonblock` | Immediately returns the accepted byte count, possibly zero | No timeout |
| `write_up_to` | Returns the full byte count | Returns the number accepted so far |
| `write_fully` | Returns the full byte count | Raises `TransferTimeoutError` |
| `write_fully?` | Returns `true` | `false` if nothing was accepted; otherwise raises `TransferTimeoutError` |

Inspect queue lengths with `port.bytes_available` and `port.bytes_to_write`.
Call `port.drain` before closing if you need to wait for queued bytes to
finish transmitting. It has no timeout and does not confirm receipt.

> [!WARNING]
> A successful write means the OS accepted the bytes, not that the device received them.
> `port.discard(:input)`, `port.discard(:output)` and `port.discard(:both)`
> **drop queued data**; they do not wait for transmission.

### Handle timeouts without losing progress

If a four-byte reply is optional, handle a missing reply separately:

```crystal
if reply = port.read_fully?(4, timeout: 1.second)
  STDOUT.write(reply)
else
  puts "No response received"
end
```

> [!IMPORTANT]
> The `?` forms of exact transfers tolerate a timeout **only before any
> bytes move**. Invalid arguments and native failures still raise. If one
> to three bytes arrive in this example, the timeout raises
> `SerialPort::TransferTimeoutError` instead of returning `nil`.

Without a timeout, a short exact transfer raises `SerialPort::IncompleteTransferError`.
So does one cut short by an error after some progress, with or without a
timeout; the error is its `cause`.
The shard does not retry. [Check progress before retrying](#check-transfer-progress).

<details>
<summary>Transfer limits and empty requests</summary>

Positive timeouts round up to whole milliseconds. Durations above
these limits raise `ArgumentError`.

| Operation | Maximum timeout |
| --- | --- |
| Wait for a byte count | `SerialPort::MAX_TRANSFER_TIMEOUT` (`UInt32::MAX.milliseconds`) |
| `read_some` and event waits | `SerialPort::MAX_READINESS_TIMEOUT` (1 ms less on Windows; otherwise the same) |

- Allocating reads and `read_available(max:)` accept counts in `0..Int32::MAX`.
  Bound lengths from the wire before allocating a buffer.
- Zero-length transfers skip I/O, even on a closed port. An explicit timeout
  must still be valid. Empty reads return an empty slice or zero.
- On POSIX, a transfer that stops making progress after a hangup, or
  that keeps waking ready yet transfers nothing (EOF without a hangup),
  returns the bytes received so far. Without any progress it raises
  `SerialPort::OSError` with `EIO`. Likewise, a native error or a close
  from another fiber after some progress returns the bytes transferred so
  far. Exact transfers then raise `IncompleteTransferError` with that
  error as `cause` (the `EIO` `OSError` after a hangup or EOF), and a
  persistent error surfaces on the next call.
- `drain` blocks the calling thread on every platform.

</details>

<details>
<summary>What does an empty read tell me?</summary>

An empty queue is not proof of connectivity: `read_available` skips the read.
After a wait, use `read_nonblock` with a nonempty buffer to try a read.
A short count alone does not tell you why a transfer stopped.

</details>

## Binary data

Use `write_byte` and `read_byte` for a single byte. For larger numbers, choose
the matching type and byte order:

```crystal
format = IO::ByteFormat::LittleEndian

port.write_byte(0x01_u8, timeout: 1.second)
port.write_bytes(42_u16, format, timeout: 1.second)

id = port.read_bytes(UInt16, format, timeout: 1.second)
```

Supported types: signed and unsigned 8-, 16-, 32-, 64- and 128-bit integers,
plus `Float32` and `Float64`. The type determines the wire size: `1` is four
bytes (`Int32`), `1_u16` is two, `1.0` is eight (`Float64`), and `1.0_f32` is four.

The optional byte and number methods follow the same [timeout rules](#handle-timeouts-without-losing-progress):
with no progress, `read_byte?` and `read_bytes?` return `nil` on timeout,
while `write_byte?` and `write_bytes?` return `false`.

A partial typed read raises before decoding. Its `partial`
contains the received prefix in wire order. For an immediate one-byte
attempt, `read_byte_nonblock` returns `nil` when no byte arrives and
`write_byte_nonblock` returns `false` when none was accepted; a zero byte is valid data.

<details>
<summary>Encode and decode a packet with multiple fields</summary>

Encode the packet in `IO::Memory` to use one write timeout. If the write
falls short, `SerialPort::TransferFailure#transferred` counts bytes across
the whole packet. Native errors do not provide this count.

In this example, the reply contains a two-byte ID and a four-byte float.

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

A single write does not guarantee atomic delivery; the receiver still needs
to identify packet boundaries.

</details>

<details>
<summary>Custom byte formats</summary>

Custom codecs borrow the byte slice only during `encode` or `decode`. Copy the
slice if you retain it. Returning `nil` or the wrong type from `decode` raises
`ArgumentError` after consuming the bytes, not a timeout. Codec exceptions
propagate unchanged. Typed writes validate the timeout and write access before
encoding; if the encoder closes or replaces the connection, the write raises
`SerialPort::ClosedError` without sending the encoded bytes.

</details>

## Share a deadline

Each timeout normally applies to **one operation**. Use
`SerialPort::Deadline` for a single time budget across several transfers.
This example sends a command and reads a length-prefixed reply. Bound the
length before allocating the payload.

```crystal
format = IO::ByteFormat::LittleEndian
deadline = SerialPort::Deadline.new(1.second)

port.write_byte(0x01_u8, timeout: deadline.remaining)
port.write_bytes(42_u16, format, timeout: deadline.remaining)

length = port.read_bytes(UInt32, format, timeout: deadline.remaining(max: 100.milliseconds))
raise "Unexpected frame size: #{length}" if length > 4096

payload = port.read_fully(length, timeout: deadline.remaining)
```

`remaining` uses a monotonic clock. A positive `max:` caps one operation
without extending the budget. Omit it to use all the time left.

| When time runs out | Exception |
| --- | --- |
| `deadline.remaining` finds no time left to start the next operation | `SerialPort::DeadlineExceededError` |
| An exact transfer in the example starts but times out before completion | `SerialPort::TransferTimeoutError` |

> [!CAUTION]
> Never pass `remaining?` directly as a timeout. It returns `nil` on expiration,
> which would request an indefinite wait. Check the value first:

```crystal
deadline = SerialPort::Deadline.new(1.second)

if timeout = deadline.remaining?(max: 100.milliseconds)
  port.read_byte?(timeout: timeout)
end
```

A deadline is not a hard real-time limit: native timeout limits and millisecond
rounding still apply, and scheduling can delay completion. Rescue
`IO::TimeoutError` for both deadline expiration and exact-transfer timeouts.
Use `duration`, `elapsed` (which keeps increasing) and `expired?` to inspect the budget.

## Wait for events

> [!NOTE]
> Use `wait` on all supported platforms. On POSIX, use
> [`wait_result` or `wait_result_into`](#inspect-what-happened-posix) to
> distinguish readiness from a timeout.

### Wait for input on one port

```crystal
buffer = Bytes.new(1024)

port.wait(:rx_ready, timeout: 1.second)
port.read_nonblock(buffer) { |bytes| STDOUT.write(bytes) }
```

Select `:tx_ready` to wait for output space, or combine flags with
`SerialPort::Event.flags(RxReady, Error)`. Match the flags to the port's access mode.

> [!IMPORTANT]
> `wait` returns normally on either an event or a timeout. It does not tell you
> which occurred. Follow it with nonblocking I/O and check the result.
> As with [blocking transfers](#read-and-write), use a positive timeout to
> limit the wait. Passing `nil` waits indefinitely.

<details>
<summary>Wait on several ports with one event set</summary>

| Question | API |
| --- | --- |
| Which ports am I monitoring? | `events.ports` |
| Which events did I register for this port? | `events.events_for(port)` |
| Which ports reported events? | `events.wait_result(timeout)` (POSIX) |

`events.each_port(:rx_ready)` visits **every port registered for input**,
not just ready ports. After each portable wait, try a nonblocking read
on both open ports (`port` and `other_port`):

```crystal
SerialPort::EventSet.open do |events|
  events.add(port, :rx_ready).add(other_port, :rx_ready)

  buffer = Bytes.new(1024)
  10.times do
    events.wait(100.milliseconds)
    events.each_port(:rx_ready) do |device|
      device.read_nonblock(buffer) { |bytes| STDOUT.write(bytes) }
    end
  end
end
```

For one port, use `SerialPort::EventSet.open(port, :rx_ready)` with a block.

</details>

> [!CAUTION]
> **Close the set before closing any registered port.** Closing or reopening a
> port invalidates its registration, even if its native handle stays the same.
> The next registration query, addition or wait closes the set and
> raises `SerialPort::ClosedError`. Closing a set does not close its ports.

<details>
<summary>Inspect event registrations and platform details</summary>

| Task | API |
| --- | --- |
| Count or check for registrations | `size`, `empty?`, `includes?(port)` |
| Check all selected flags | `includes?(port, :rx_ready)` |
| Get a mask | `events_for(port)`, `events[port]?` |
| Get a mask or raise `KeyError` | `events[port]` |
| Supply a fallback for an absent port | `fetch(port, :none)`, `fetch(port, nil)`, `fetch(port, fallback: false)` or a fallback block |

Use `each_registration` to visit ports and masks together in insertion order.
Combined filters require all requested flags. Additions inside an iteration block
are not visited until the next iteration; closing the set stops iteration.
Every registration query checks all connections for staleness (O(n)).
A closed set is empty; stale registrations raise instead of returning a fallback.

For repeated queries or iterator operations, take a snapshot with `ports`,
`ports(:rx_ready)` or `to_h`. The independent collections contain the original
port objects, not copies. They can outlive the set but don't guarantee that
the ports are still open.

- Combine event flags in one registration per port. Register at least one port
  before waiting. A native registration failure closes the set.
- POSIX waits suspend only the calling fiber. They measure a monotonic deadline
  that starts after setup and rounds up to milliseconds. Invalid descriptors
  raise `SerialPort::OSError`. Error-only selections sleep until the system
  signals an error or a hangup; on macOS and the BSDs, ttys receiving data
  also wake them, at most about every 10 milliseconds. Closing a registered
  port, or the set from another fiber, wakes the wait, which raises
  `SerialPort::ClosedError`. On macOS and the BSDs, Crystal versions before
  1.22 poll error-only waits and waits on more than one descriptor every
  10 milliseconds, including a single port waiting for both `:rx_ready` and
  `:tx_ready`.
  Readiness is polled again at least once a second. If a descriptor cannot
  be watched, waits poll every 10 milliseconds instead and the first such
  fallback logs a warning to the `serialport` log source.
- Windows allows 64 wait handles per set. RX and error share a handle; TX uses
  another. Exceeding the limit raises `ArgumentError` without changing the set.

</details>

### Inspect what happened (POSIX)

```crystal
buffer = Bytes.new(1024)
status = port.wait_result(:rx_ready, timeout: 1.second)

puts "Timed out" if status.timeout?
if status.rx_ready?
  port.read_nonblock(buffer) { |bytes| STDOUT.write(bytes) }
end
puts "Hangup" if status.hangup?
puts "Device error" if status.error?
```

`WaitStatus` flags can overlap: a hangup or error can accompany readable data,
even if not requested. If input is ready, try reading it before closing.
Readiness is a snapshot, not a guarantee of success.

> [!WARNING]
> An error-only wait is not a portable disconnect monitor. On some systems
> a hangup does not wake it. Include `:rx_ready` when monitoring input.

<details>
<summary>POSIX: readiness results and reusable storage</summary>

`events.wait_result(timeout)` returns a new hash of ports with observed events.
Keys use object identity, in registration order. An empty hash means timeout.
For repeated waits, reuse an identity-keyed destination:

```crystal
SerialPort::EventSet.open(port, :rx_ready) do |events|
  ready = Hash(SerialPort::Port, SerialPort::WaitStatus).new.compare_by_identity

  10.times do
    events.wait_result_into(ready, timeout: 100.milliseconds)
    ready.each { |device, status| puts "#{device.name}: #{status}" }
  end
end
```

`wait_result_into` returns the same hash. Validation errors leave it unchanged;
timeouts and polling failures leave it empty. Do not share the hash during a wait.
Nested waits and registrations from destination callbacks raise `InvalidStateError`.
Use `wait_result` to keep independent snapshots.

</details>

## Signals and breaks

Read the input lines once to check several flags from the same snapshot:

```crystal
signals = port.signals

puts "CTS and DSR asserted" if signals.cts? && signals.dsr?
puts "Carrier detected" if signals.dcd?
puts "Ringing" if signals.ri?
```

To send a timed break, use a positive duration:

```crystal
port.send_break(100.milliseconds)
```

<details>
<summary>Control the break interval yourself</summary>

```crystal
port.with_break { sleep 100.milliseconds }
```

Both scoped forms attempt to release the break even if the block raises.
They leave a replacement connection alone. Give the scope exclusive access
to the port, including while the fiber sleeps.

- Don't nest breaks or call `start_break` or `end_break` inside a scoped break.
- Outside a scope, each manual request reaches the device. Requests don't
  stack: one successful `end_break` clears the tracked state.
- `break_active?` reports the wrapper's state, not a hardware measurement.
  The shard permits breaks in any open mode, subject to driver support.

</details>

## Ownership and concurrency

> [!IMPORTANT]
> The wrapper does not lock ports or event sets. Coordinate access across
> threads and fibers, including across yields in a block.
> On a shared port, run one operation at a time, except that on POSIX one
> fiber may read while another writes. Wait for active I/O to finish
> before closing the port, except as described for POSIX below.

- **Ports:** Keep the connection open throughout a transfer. On POSIX, a
  reader and a writer fiber wait independently, and an error that cuts
  one's transfer short is never reported by the other. A fiber may also
  close a port that other fibers on the same thread are waiting on:
  closing wakes them, and their transfers or waits raise
  `SerialPort::ClosedError` or return the progress made so far. Across
  threads, closing still wakes waiting fibers, but a fiber may be inside a
  native call on the descriptor at that moment, which can then reach
  another file that reused its number. Stop such workers before closing,
  for example with finite timeouts, as on other platforms.
- **Event sets:** Don't overlap queries, registration or waits on the same
  set. It retains its ports until closed and cannot be duplicated.
- **Buffers:** Keep the storage alive. Give a read exclusive access to its
  destination. Don't modify a write's source until the write returns.
  This includes overlapping slices, even across different ports.

<details>
<summary>Resource ownership and advanced synchronization</summary>

- Copies: `port.dup` creates an independent closed base port; `SerialPort::Port.copy_from(ptr)`
  copies a borrowed descriptor. Override `copy_from` to customize discovery.
  `config.dup`, `config.with` and `config.merge` create independent base configurations.
  These copies do not preserve subclass-specific state.
- `handle` borrows the OS handle; `handle?` returns `nil` on closed or retired
  ports but still raises native errors. Keep owners alive while using borrowed
  handles or pointers from `to_unsafe`; never close borrowed handles or use
  them after the connection closes.

When coordinating separate read/write access, input queue checks and input-only
discards count as reads; output queue checks, output-only discards and `drain`
count as writes. A pre-registered RX-only or TX-only wait counts as a read or
write, respectively. Register with exclusive access and serialize
`Port#wait` and `Port#wait_result` with other port operations.

</details>

## Handle errors

If a scoped port operation and its cleanup both fail, the original exception
takes precedence. The shard tries to log the cleanup failure under `serialport`.

### Check transfer progress

The following example expects a four-byte reply:

```crystal
begin
  reply = port.read_fully(4, timeout: 1.second)
  puts reply.hexstring
rescue ex : SerialPort::TransferFailure
  STDERR.puts "Received #{ex.transferred} of #{ex.expected} bytes"
  if prefix = ex.partial
    STDERR.puts prefix.hexstring unless prefix.empty?
  end
end
```

> [!WARNING]
> A timeout doesn't mean that nothing happened. Retrying an entire write
> after a partial transfer can send the same bytes twice.

<details>
<summary>Inspect a failed transfer and identify the remaining bytes</summary>

Rescue `SerialPort::TransferFailure` for both short-transfer error types. Its
`transferred`, `expected` and `remaining` properties count bytes, not characters.
Use `read?`, `write?` and `progress?` to inspect the failure.

For allocating and typed reads, `partial` is an independent copy of the
received prefix (possibly empty). For writes and reads into a caller-provided
buffer, it is `nil`; any received bytes are already in your buffer.

```crystal
payload = "café".to_slice
begin
  port.write_fully(payload, timeout: 1.second)
rescue error : SerialPort::TransferTimeoutError
  remaining = payload[error.transferred..]
  puts "Accepted #{error.transferred} bytes; #{remaining.size} remain"
  raise error
end
```

A timeout can split a UTF-8 character. Slice bytes, not characters.

</details>

<details>
<summary>Which exception should I rescue?</summary>

Use `SerialPort::Failure` to catch shard errors, short exact transfers and
expired deadlines together. Invalid wrapper arguments raise `ArgumentError`
separately. The names below are in the `SerialPort` namespace.

| Rescue | When |
| --- | --- |
| `TransferTimeoutError` | A timed exact transfer fell short. |
| `IncompleteTransferError` | An exact transfer without a timeout fell short, or an error cut one short after some progress (see `cause`). |
| `DeadlineExceededError` | The shared budget expired before the next operation. Check `duration` and `elapsed`. |
| `InvalidStateError` | The operation conflicts with the mode or current state. Includes `ClosedError` and `ConfigurationConflictError`. |
| `UnsupportedOperationError` | The wrapper doesn't support the requested operation. |
| `NativeError` | A native operation failed. Inspect `return_code`; for `OSError`, also check `os_error_code`. |

`TransferFailure` covers the first two rows. `Error` covers the last three,
not transfer failures or expired deadlines. A native `InvalidArgumentError`
is distinct from Crystal's `ArgumentError`.

</details>

## Development

From the repository root, leave `SERIALPORT_LOOPBACK` unset to skip hardware tests:

```sh
shards install
crystal spec --order random
```

> [!CAUTION]
> The optional loopback specs **change settings, discard data and write bytes**. Use only a dedicated test port with TX connected to RX.

<details>
<summary>Run the loopback specs on a dedicated port</summary>

Replace the example device name with your test port:

```sh
SERIALPORT_LOOPBACK=/dev/ttyUSB0 crystal spec
```

See [the loopback specs](spec/loopback_spec.cr) for the setup and transfers.

</details>

## Contributing

1. [Fork the repository](https://github.com/Sija/serialport.cr/fork).
2. Create a branch, for example `git switch -c feature/my-change`.
3. Make your changes and run `crystal spec`.
4. Commit your changes and push the branch to your fork.
5. Open a pull request.

## Contributors

- [@Sija](https://github.com/Sija) — Sijawusz Pur Rahnama, creator and maintainer
