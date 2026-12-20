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
```

### Choosing an operation

| Intent | API |
| --- | --- |
| Iterate names or get an array | `Port.each_name`, `Port.names` |
| Discover ports with metadata | `Port.each`, `Port.find` |
| Open for the duration of a block | `Port.open { ... }` |
| Verify requested settings | `Config#matches?` |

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
The wrapper cannot safely close an unowned handle after a failed open.

When the OS reports a baud rate of zero at open, 0.1.2 substitutes 9600.
Set the baud rate explicitly if your protocol requires a particular speed.

`port.readable?` and `port.writable?` report the access mode requested
when opening the port. Both return `false` when closed. They do not check
whether the device is still connected, whether data or output space is
available, or whether the OS will accept the next operation.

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
| Derive a copy, optionally clearing fields with `nil` | `config.with` |
| Combine configurations, ignoring unspecified fields | `config.merge` |

Use `data_bits` from 5 through 8 and `stop_bits` of 1 or 2. Other counts
raise `ArgumentError` before reaching the driver. A device may impose
further restrictions on combinations of settings.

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

For lookup by a runtime symbol, use `settings.to_h`. This independent hash
includes every field. Use `settings.to_h.compact` to omit unspecified fields.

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

Except for the resolver row, the last two columns describe keyword inputs before any block edits.
A flow-control preset can change multiple handshake fields together.
Both configuration and direct setters reject negative
values, undefined enum members and explicit `Invalid` sentinels. Device-specific
constraints are checked when the settings are applied.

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
