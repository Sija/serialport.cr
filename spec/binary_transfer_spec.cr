require "./spec_helper"

private class BinaryPort < TestPort
  getter timeouts = [] of Time::Span?
  property input = Bytes.empty

  def read_up_to(buffer : Bytes, timeout : Time::Span? = nil) : Int32
    timeouts << timeout
    buffer.copy_from(input)
    input.size
  end
end

describe SerialPort::Port, "#read_bytes" do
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
