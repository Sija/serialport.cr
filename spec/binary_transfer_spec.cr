require "./spec_helper"

private class BinaryPort < TestPort
  getter timeouts = [] of Time::Span?
  getter read_requests = [] of Tuple(Int32, Time::Span?)
  getter write_requests = [] of Tuple(Int32, Time::Span?)
  property input = Bytes.empty
  getter output = Bytes.empty
  property limit : Int32?
  property read_error : Exception?
  property write_error : Exception?

  def initialize
    super
    open
  end

  def write_up_to(data : String | Bytes, timeout : Time::Span? = nil) : Int32
    timeouts << timeout
    write_requests << {data.bytesize, timeout}
    if error = write_error
      raise error
    end
    @output = data.to_slice[0, limit || data.bytesize].dup
    output.size
  end

  def read_up_to(buffer : Bytes, timeout : Time::Span? = nil) : Int32
    timeouts << timeout
    read_requests << {buffer.size, timeout}
    if error = read_error
      raise error
    end
    buffer.copy_from(input)
    input.size
  end
end

private class CallbackByteFormat
  include IO::ByteFormat

  getter calls = 0

  def initialize(&@callback : ->)
  end

  def encode(int, bytes : Bytes)
    @calls += 1
    @callback.call
    IO::ByteFormat::BigEndian.encode(int, bytes)
  end

  def encode(int, io : IO)
    IO::ByteFormat::BigEndian.encode(int, io)
  end

  def decode(int, io : IO)
    IO::ByteFormat::BigEndian.decode(int, io)
  end

  def decode(int, bytes : Bytes)
    IO::ByteFormat::BigEndian.decode(int, bytes)
  end
end

private class DecoderByteFormat < CallbackByteFormat
  property result : (UInt16 | Int32)?
  property error : Exception?
  getter decode_calls = 0

  def initialize
    super { }
  end

  def decode(int : UInt16.class, bytes : Bytes)
    @decode_calls += 1
    if error = self.error
      raise error
    end
    result
  end
end

# Compare floating-point representations rather than numeric equality so
# signed zero and NaN payloads are preserved.
private def wire_bits(value : Float32) : UInt32
  value.unsafe_as(UInt32)
end

private def wire_bits(value : Float64) : UInt64
  value.unsafe_as(UInt64)
end

private def wire_bits(value : Int)
  value
end

private def check_interoperability(port : BinaryPort, value : T, format : IO::ByteFormat) forall T
  port.write_bytes(value, format)
  port.output.size.should eq(sizeof(T))

  encoded_by_port = IO::Memory.new(port.output)
  wire_bits(encoded_by_port.read_bytes(T, format)).should eq(wire_bits(value))

  encoded_by_crystal = IO::Memory.new
  encoded_by_crystal.write_bytes(value, format)
  port.output.should eq(encoded_by_crystal.to_slice)
  port.write_bytes?(value, format, timeout: 1.second).should be_true
  port.output.should eq(encoded_by_crystal.to_slice)
  port.input = encoded_by_crystal.to_slice
  wire_bits(port.read_bytes(T, format)).should eq(wire_bits(value))
  optional = port.read_bytes?(T, format, timeout: 1.second).should_not be_nil
  wire_bits(optional).should eq(wire_bits(value))
end

describe SerialPort::Port, "#read_bytes" do
  it "transfers the same byte through the single-byte and typed APIs" do
    port = BinaryPort.new
    {IO::ByteFormat::LittleEndian, IO::ByteFormat::BigEndian}.each do |format|
      {0_u8, 255_u8}.each do |byte|
        port.write_byte(byte)
        port.input = port.output
        port.write_bytes(byte, format)
        port.output.should eq(port.input)
        port.read_byte.should eq(port.read_bytes(UInt8, format))
      end
    end
  end

  it "supports exactly the fixed-width integer and floating-point types" do
    SerialPort::Port::BINARY_TYPES.should eq({
      Int8, UInt8, Int16, UInt16, Int32, UInt32, Int64, UInt64,
      Int128, UInt128, Float32, Float64,
    })
  end

  it "decodes fixed-width integers and floats with explicit byte order" do
    port = BinaryPort.new
    port.input = Bytes[0x34, 0x12]
    port.read_bytes(UInt16, IO::ByteFormat::LittleEndian, timeout: 1.second).should eq(0x1234_u16)
    port.read_bytes(UInt16, IO::ByteFormat::BigEndian).should eq(0x3412_u16)
    port.input = Bytes[0xff, 0xfe]
    port.read_bytes(Int16, IO::ByteFormat::BigEndian).should eq(-2_i16)
    port.input = Bytes[0x3f, 0xa0, 0, 0]
    port.read_bytes(Float32, IO::ByteFormat::BigEndian).should eq(1.25_f32)
    port.timeouts.should eq([1.second, nil, nil, nil])
  end

  it "preserves incomplete input without decoding or retrying" do
    port = BinaryPort.new
    port.input = Bytes[0x42]
    error = expect_raises(SerialPort::TransferTimeoutError) do
      port.read_bytes(UInt32, IO::ByteFormat::BigEndian, 10.milliseconds)
    end
    error.expected.should eq(4)
    error.partial.should eq(Bytes[0x42])
    error = expect_raises(SerialPort::IncompleteTransferError) do
      port.read_bytes(UInt16, IO::ByteFormat::LittleEndian)
    end
    error.partial.should eq(Bytes[0x42])
    port.timeouts.should eq([10.milliseconds, nil])
  end

  it "validates the timeout and port state" do
    port = TestPort.new
    expect_raises(ArgumentError) { port.read_bytes(UInt16, IO::ByteFormat::BigEndian, Time::Span::ZERO) }
    expect_raises(SerialPort::ClosedError) { port.read_bytes(UInt16, IO::ByteFormat::BigEndian) }
  end
end

describe SerialPort::Port, "#read_bytes?" do
  it "rejects invalid custom decoder results after a complete transfer" do
    port = BinaryPort.new
    port.input = Bytes[0, 42]
    format = DecoderByteFormat.new

    {nil, 42_i32}.each do |result|
      format.result = result
      {1.second, nil}.each do |timeout|
        message = "Decoder for UInt16 returned #{result.class}; expected UInt16"
        expect_raises(ArgumentError, message) do
          port.read_bytes?(UInt16, format, timeout)
        end
        expect_raises(ArgumentError, message) do
          port.read_bytes(UInt16, format, timeout)
        end
      end
    end
    format.decode_calls.should eq(8)
    port.read_requests.size.should eq(8)
  end

  it "does not call custom decoders for incomplete transfers" do
    port = BinaryPort.new
    format = DecoderByteFormat.new
    format.error = Exception.new("Unexpected decode")
    port.read_bytes?(UInt16, format, 1.second).should be_nil
    expect_raises(SerialPort::TransferTimeoutError) { port.read_bytes(UInt16, format, 1.second) }
    expect_raises(SerialPort::IncompleteTransferError) { port.read_bytes?(UInt16, format) }
    port.input = Bytes[42]
    expect_raises(SerialPort::TransferTimeoutError) { port.read_bytes?(UInt16, format, 1.second) }
    expect_raises(SerialPort::IncompleteTransferError) { port.read_bytes(UInt16, format) }
    format.decode_calls.should eq(0)
  end

  it "preserves custom decoder exceptions and successful values" do
    port = BinaryPort.new
    port.input = Bytes[0, 42]
    format = DecoderByteFormat.new
    error = Exception.new("Decoding failed")
    format.error = error
    expect_raises(Exception) { port.read_bytes(UInt16, format, 1.second) }.should be(error)
    expect_raises(Exception) { port.read_bytes?(UInt16, format) }.should be(error)
    format.error = nil
    format.result = 0_u16
    port.read_bytes(UInt16, format).should eq(0_u16)
    port.read_bytes?(UInt16, format, 1.second).should eq(0_u16)
    format.decode_calls.should eq(4)
    port.read_requests.size.should eq(4)
  end

  it "issues the same single read for either API at every supported width" do
    format = IO::ByteFormat::BigEndian
    timeout = 100.milliseconds

    {% for type in SerialPort::Port::BINARY_TYPES %}
      exact, optional = BinaryPort.new, BinaryPort.new
      width = sizeof({{ type }})
      exact.input = optional.input = Bytes.new(width)

      exact_value = exact.read_bytes({{ type }}, format, timeout)
      optional_value = optional.read_bytes?({{ type }}, format, timeout).should_not be_nil
      wire_bits(exact_value).should eq(wire_bits(optional_value))

      exact.input = optional.input = Bytes.empty
      error = expect_raises(SerialPort::TransferTimeoutError) do
        exact.read_bytes({{ type }}, format, timeout)
      end
      error.read?.should be_true
      error.transferred.should eq(0)
      error.expected.should eq(width)
      error.partial.should_not(be_nil).should be_empty
      optional.read_bytes?({{ type }}, format, timeout).should be_nil

      expect_raises(SerialPort::IncompleteTransferError) do
        exact.read_bytes({{ type }}, format)
      end.partial.should_not(be_nil).should be_empty
      expect_raises(SerialPort::IncompleteTransferError) do
        optional.read_bytes?({{ type }}, format)
      end.partial.should_not(be_nil).should be_empty

      exact.read_requests.should eq([{width, timeout}, {width, timeout}, {width, nil}])
      optional.read_requests.should eq(exact.read_requests)
    {% end %}
  end

  it "returns nil only when a finite timeout receives no bytes" do
    port = BinaryPort.new
    format = IO::ByteFormat::BigEndian
    port.read_bytes?(UInt16, format, timeout: 100.milliseconds).should be_nil
    port.input = Bytes[0, 0]
    port.read_bytes?(UInt16, format, timeout: 100.milliseconds).should eq(0_u16)
    port.read_bytes?(UInt16, format).should eq(0_u16)
    port.timeouts.should eq([100.milliseconds, 100.milliseconds, nil])
  end

  it "raises on partial input after a finite timeout and preserves the received bytes" do
    port = BinaryPort.new
    port.input = Bytes[0x42]
    format = IO::ByteFormat::LittleEndian
    error = expect_raises(SerialPort::TransferTimeoutError) do
      port.read_bytes?(UInt16, format, timeout: 10.milliseconds)
    end
    error.read?.should be_true
    error.transferred.should eq(1)
    error.expected.should eq(2)
    port.timeouts.should eq([10.milliseconds])
    port.input = Bytes[0xff, 0xff]
    port.read_bytes?(UInt16, format, timeout: 10.milliseconds).should eq(0xffff_u16)
    error.partial.should eq(Bytes[0x42])
  end

  it "raises for both empty and partial indefinite reads" do
    port = BinaryPort.new
    format = IO::ByteFormat::BigEndian
    [Bytes.empty, Bytes[0x12]].each do |prefix|
      port.input = prefix
      error = expect_raises(SerialPort::IncompleteTransferError) do
        port.read_bytes?(UInt16, format)
      end
      error.read?.should be_true
      error.transferred.should eq(prefix.size)
      error.expected.should eq(2)
      error.partial.should eq(prefix)
    end
    port.timeouts.should eq([nil, nil])
  end

  it "propagates native failures without retrying in either read API" do
    port = BinaryPort.new
    error = SerialPort::OSError.new("Disconnected", 5)
    port.read_error = error
    expect_raises(SerialPort::OSError) do
      port.read_bytes?(UInt16, IO::ByteFormat::BigEndian, timeout: 1.second)
    end.should be(error)
    expect_raises(SerialPort::OSError) do
      port.read_bytes(UInt16, IO::ByteFormat::BigEndian, timeout: 1.second)
    end.should be(error)
    port.read_requests.should eq([{2, 1.second}, {2, 1.second}])
  end

  it "validates the timeout and port state" do
    port = TestPort.new
    format = IO::ByteFormat::BigEndian
    expect_raises(ArgumentError) { port.read_bytes?(UInt16, format, Time::Span::ZERO) }
    expect_raises(ArgumentError) { port.read_bytes?(UInt16, format, -1.millisecond) }
    expect_raises(SerialPort::ClosedError) { port.read_bytes?(UInt16, format) }
    expect_raises(SerialPort::ClosedError) { port.read_bytes?(UInt16, format, 1.second) }
  end
end

describe SerialPort::Port, "#write_bytes" do
  it "writes exact integer and floating point representations" do
    port = BinaryPort.new
    port.write_bytes(0x1234_u16, IO::ByteFormat::LittleEndian, timeout: 1.second).should be_nil
    port.output.should eq(Bytes[0x34, 0x12])
    port.write_bytes(-2_i16, IO::ByteFormat::BigEndian)
    port.output.should eq(Bytes[0xff, 0xfe])
    port.write_bytes(1.25_f32, IO::ByteFormat::BigEndian)
    port.output.should eq(Bytes[0x3f, 0xa0, 0, 0])
    port.timeouts.should eq([1.second, nil, nil])
  end

  it "interoperates with Crystal integer encoding at every supported width in both byte orders" do
    port = BinaryPort.new
    {% for type in [Int8, UInt8, Int16, UInt16, Int32, UInt32, Int64, UInt64, Int128, UInt128] %}
      {IO::ByteFormat::LittleEndian, IO::ByteFormat::BigEndian}.each do |format|
        { {{ type }}::MIN, {{ type }}.new(42), {{ type }}::MAX }.each do |value|
          check_interoperability(port, value, format)
        end
      end
    {% end %}
  end

  it "interoperates with Crystal floating-point encoding without changing bit patterns" do
    port = BinaryPort.new
    {IO::ByteFormat::LittleEndian, IO::ByteFormat::BigEndian}.each do |format|
      {
        42.0_f32, 1.25_f32, 0.0_f32, -0.0_f32,
        Float32::INFINITY, -Float32::INFINITY,
        0x7fc12345_u32.unsafe_as(Float32), 0xffc54321_u32.unsafe_as(Float32),
      }.each do |value|
        check_interoperability(port, value, format)
      end

      {
        42.0, 1.25, 0.0, -0.0,
        Float64::INFINITY, -Float64::INFINITY,
        0x7ff8123456789abc_u64.unsafe_as(Float64), 0xfff8abcdef012345_u64.unsafe_as(Float64),
      }.each do |value|
        check_interoperability(port, value, format)
      end
    end
  end

  it "writes numbers using the width inferred for their literal type" do
    port = BinaryPort.new
    format = IO::ByteFormat::BigEndian

    port.write_bytes(1, format)
    port.output.should eq(Bytes[0, 0, 0, 1])

    port.write_bytes(1_u8, format)
    port.output.should eq(Bytes[1])

    port.write_bytes(1_u16, format)
    port.output.should eq(Bytes[0, 1])

    port.write_bytes(1.0, format)
    port.output.should eq(Bytes[0x3f, 0xf0, 0, 0, 0, 0, 0, 0])

    port.write_bytes(1.0_f32, format)
    port.output.should eq(Bytes[0x3f, 0x80, 0, 0])
  end

  it "reports accepted bytes and never retries a short write" do
    port = BinaryPort.new
    port.limit = 1
    error = expect_raises(SerialPort::TransferTimeoutError) do
      port.write_bytes(0x1234_u16, IO::ByteFormat::BigEndian, 1.second)
    end
    error.write?.should be_true
    error.transferred.should eq(1)
    error.expected.should eq(2)
    error.partial.should be_nil
    port.output.should eq(Bytes[0x12])
    expect_raises(SerialPort::IncompleteTransferError) do
      port.write_bytes(0x1234_u16, IO::ByteFormat::BigEndian)
    end
    port.timeouts.should eq([1.second, nil])
  end
end

describe SerialPort::Port, "#write_bytes?" do
  it "validates the timeout and writable connection before invoking a custom encoder" do
    port = BinaryPort.new
    format = CallbackByteFormat.new { raise "Unexpected encoding" }
    port.close

    expect_raises(ArgumentError, "Zero timeout") { port.write_bytes?(42_u16, format, Time::Span::ZERO) }
    expect_raises(ArgumentError, "Negative timeout") { port.write_bytes(42_u16, format, -1.millisecond) }
    expect_raises(SerialPort::ClosedError) { port.write_bytes?(42_u16, format) }
    port.open(:read)
    expect_raises(SerialPort::InvalidStateError, "not writable") { port.write_bytes(42_u16, format) }
    format.calls.should eq(0)
    port.write_requests.should be_empty
  end

  it "does not write when the encoder closes or replaces the connection" do
    [false, true].each do |replace|
      port = BinaryPort.new
      format = CallbackByteFormat.new do
        port.close
        port.open(:write) if replace
      end

      expect_raises(SerialPort::ClosedError, "Port connection changed") do
        port.write_bytes?(42_u16, format, 1.second)
      end
      format.calls.should eq(1)
      port.write_requests.should be_empty
      port.open?.should eq(replace)
    end
  end

  it "propagates encoder errors and delegates a successful encoding once" do
    port = BinaryPort.new
    error = Exception.new("Encoding failed")
    failing = CallbackByteFormat.new { raise error }
    expect_raises(Exception) { port.write_bytes(42_u16, failing) }.should be(error)
    port.write_requests.should be_empty

    format = CallbackByteFormat.new { }
    port.write_bytes?(42_u16, format, 1.second).should be_true
    format.calls.should eq(1)
    port.output.should eq(Bytes[0, 42])
    port.write_requests.should eq([{2, 1.second}])
  end

  it "issues the same single write for either API at every supported width" do
    format = IO::ByteFormat::BigEndian
    timeout = 100.milliseconds

    {% for type in SerialPort::Port::BINARY_TYPES %}
      exact, optional = BinaryPort.new, BinaryPort.new
      width = sizeof({{ type }})
      value = {{ type }}.new(42)
      exact.write_bytes(value, format, timeout).should be_nil
      optional.write_bytes?(value, format, timeout).should be_true
      optional.output.should eq(exact.output)

      exact.limit = optional.limit = 0
      error = expect_raises(SerialPort::TransferTimeoutError) do
        exact.write_bytes(value, format, timeout)
      end
      error.write?.should be_true
      error.transferred.should eq(0)
      error.expected.should eq(width)
      error.partial.should be_nil
      optional.write_bytes?(value, format, timeout).should be_false
      optional.output.should be_empty

      error = expect_raises(SerialPort::IncompleteTransferError) do
        exact.write_bytes(value, format)
      end
      error.transferred.should eq(0)
      error.expected.should eq(width)
      error = expect_raises(SerialPort::IncompleteTransferError) do
        optional.write_bytes?(value, format)
      end
      error.write?.should be_true
      error.transferred.should eq(0)
      error.expected.should eq(width)
      error.partial.should be_nil

      exact.write_requests.should eq([{width, timeout}, {width, timeout}, {width, nil}])
      optional.write_requests.should eq(exact.write_requests)
    {% end %}
  end

  it "reports accepted bytes and never retries a partially accepted value" do
    port = BinaryPort.new
    port.limit = 1
    format = IO::ByteFormat::LittleEndian
    error = expect_raises(SerialPort::TransferTimeoutError) do
      port.write_bytes?(0x1234_u16, format, 1.second)
    end
    error.write?.should be_true
    error.transferred.should eq(1)
    error.expected.should eq(2)
    error.partial.should be_nil
    port.output.should eq(Bytes[0x34])

    error = expect_raises(SerialPort::IncompleteTransferError) do
      port.write_bytes?(0x1234_u16, format)
    end
    error.write?.should be_true
    error.transferred.should eq(1)
    error.expected.should eq(2)
    error.partial.should be_nil
    port.write_requests.should eq([{2, 1.second}, {2, nil}])
  end

  it "propagates native failures without retrying in either write API" do
    port = BinaryPort.new
    error = SerialPort::OSError.new("Disconnected", 5)
    port.write_error = error
    expect_raises(SerialPort::OSError) do
      port.write_bytes?(42_u16, IO::ByteFormat::BigEndian, timeout: 1.second)
    end.should be(error)
    expect_raises(SerialPort::OSError) do
      port.write_bytes(42_u16, IO::ByteFormat::BigEndian, timeout: 1.second)
    end.should be(error)
    port.write_requests.should eq([{2, 1.second}, {2, 1.second}])
  end

  it "validates the timeout and port state" do
    port = TestPort.new
    format = IO::ByteFormat::BigEndian
    expect_raises(ArgumentError) { port.write_bytes?(42_u16, format, Time::Span::ZERO) }
    expect_raises(ArgumentError) { port.write_bytes?(42_u16, format, -1.millisecond) }
    expect_raises(SerialPort::ClosedError) { port.write_bytes?(42_u16, format) }
    expect_raises(SerialPort::ClosedError) { port.write_bytes?(42_u16, format, 1.second) }
  end
end
