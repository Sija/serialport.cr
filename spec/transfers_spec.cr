require "./spec_helper"

# A short blocking transfer signals timeout, not a request to retry.
private class TransferPort < TestPort
  getter received : Bytes = Bytes[0x01, 0x02, 0x03, 0x04]
  getter written = Array(UInt8).new
  getter timeouts = Array(Time::Span?).new

  def initialize(@count : Int32)
    super()
    open
  end

  def read_up_to(buffer : Bytes, timeout : Time::Span? = nil) : Int32
    timeouts << timeout
    buffer.copy_from(received[0, @count])
    @count
  end

  def write_up_to(data : String | Bytes, timeout : Time::Span? = nil) : Int32
    timeouts << timeout
    written.concat(data.to_slice[0, @count])
    @count
  end
end

describe SerialPort::Port do
  it "checks port state only for nonempty transfers" do
    port = TestPort.new
    port.read_fully(Bytes.empty).should eq(0)
    port.write_fully("").should eq(0)
    expect_raises(SerialPort::ClosedError) { port.read_fully(Bytes.new(1), 1.nanosecond) }
    expect_raises(SerialPort::ClosedError) { port.write_fully("A", 1.nanosecond) }
  end

  it "reads a complete buffer with an indefinite timeout" do
    port = TransferPort.new(4)
    buffer = Bytes.new(4)
    port.read_fully(buffer).should eq(4)
    buffer.should eq(port.received)
    port.timeouts.should eq([nil])
  end

  it "writes a complete binary string using the requested timeout" do
    port = TransferPort.new(4)
    data = "\0éA"
    port.write_fully(data, 1.second).should eq(4)
    port.written.should eq(data.bytes)
    port.timeouts.should eq([1.second])
  end

  it "preserves the received prefix on timeout without retrying" do
    port = TransferPort.new(2)
    buffer = Bytes.new(4, 255_u8)
    error = expect_raises(SerialPort::TransferTimeoutError, "2 of 4 bytes") do
      port.read_fully(buffer, 1.second)
    end
    error.should be_a(IO::TimeoutError)
    error.operation.read?.should be_true
    error.transferred.should eq(2)
    error.expected.should eq(4)
    buffer.should eq(Bytes[1, 2, 255, 255])
    port.timeouts.should eq([1.second])
  end

  it "reports accepted bytes without retrying a short write" do
    port = TransferPort.new(1)
    error = expect_raises(SerialPort::TransferTimeoutError, "1 of 4 bytes") do
      port.write_fully("\0éA", 100.milliseconds)
    end
    error.operation.write?.should be_true
    error.transferred.should eq(1)
    error.expected.should eq(4)
    port.timeouts.should eq([100.milliseconds])
    port.written.should eq([0_u8])
  end

  it "reports a timeout before the first byte" do
    port = TransferPort.new(0)
    error = expect_raises(SerialPort::TransferTimeoutError) { port.read_fully(Bytes.new(2), 1.second) }
    error.transferred.should eq(0)
    error.expected.should eq(2)
  end

  it "does not report a timeout for an unexpected short indefinite transfer" do
    port = TransferPort.new(1)
    error = expect_raises(IO::Error, "1 of 2 bytes") { port.write_fully(Bytes[1, 2]) }
    error.should_not be_a(IO::TimeoutError)
    port.timeouts.should eq([nil])
  end

  it "validates the timeout even for an empty transfer" do
    port = TestPort.new
    expect_raises(ArgumentError) { port.read_fully(Bytes.empty, Time::Span::ZERO) }
    expect_raises(ArgumentError) { port.write_fully("", -1.nanosecond) }
    expect_raises(ArgumentError) { port.write_fully("", UInt32::MAX.milliseconds + 1.nanosecond) }
  end

  it "rejects nonempty read-only buffers" do
    expect_raises(ArgumentError) { TestPort.new.read_fully("abc".to_slice) }
  end
end
