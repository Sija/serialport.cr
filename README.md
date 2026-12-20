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
```

## Development

Run `crystal spec` with Crystal 1.19.0 and the latest supported 1.x version.

## Contributing

1. Fork it ( https://github.com/sija/serialport.cr/fork )
2. Create your feature branch (git checkout -b my-new-feature)
3. Commit your changes (git commit -am 'Add some feature')
4. Push to the branch (git push origin my-new-feature)
5. Create a new Pull Request

## Contributors

- [@Sija](https://github.com/Sija) Sijawusz Pur Rahnama - creator, maintainer
