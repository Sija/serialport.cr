require "./spec_helper"

# Models short transfers without requiring serial hardware.
private class TransferPort < TestPort
  getter received : Bytes = Bytes[0x01, 0x02, 0x03, 0x04]
  getter written = Array(UInt8).new
  getter timeouts = Array(Time::Span?).new

  @position = 0

  def initialize(@counts : Array(Int32), @delay : Time::Span = Time::Span::ZERO)
    super()
    open(:read_write)
  end

  def read_up_to(buffer : Bytes, timeout : Time::Span? = nil) : Int32
    count = next_count(timeout)
    buffer.copy_from(received[@position, count])
    @position += count
    count
  end

  def write_up_to(data : String | Bytes, timeout : Time::Span? = nil) : Int32
    count = next_count(timeout)
    written.concat(data.to_slice[0, count])
    count
  end

  private def next_count(timeout)
    timeouts << timeout
    sleep @delay if @delay.positive?
    @counts.shift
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

  it "reads a complete buffer across short transfers" do
    port = TransferPort.new([1, 2, 1])
    buffer = Bytes.new(4)
    port.read_fully(buffer).should eq(4)
    buffer.should eq(port.received)
    port.timeouts.should eq([nil, nil, nil])
  end

  it "writes a complete binary string across short transfers" do
    port = TransferPort.new([1, 2, 1])
    data = "\0éA"
    port.write_fully(data).should eq(4)
    port.written.should eq(data.bytes)
  end

  it "shares a single timeout budget across partial transfers" do
    port = TransferPort.new([1, 1, 2], 1.millisecond)
    port.write_fully(Bytes[0, 1, 2, 3], 1.second).should eq(4)
    first, second, third = port.timeouts.map(&.should_not(be_nil))
    first.should be <= 1.second
    second.should be < first
    third.should be < second
    third.should be > Time::Span::ZERO
  end

  it "reports how much was read on timeout" do
    port = TransferPort.new([2, 0])
    buffer = Bytes.new(4)
    error = expect_raises(SerialPort::TransferTimeoutError, "2 of 4 bytes") do
      port.read_fully(buffer, 1.second)
    end
    error.should be_a(IO::TimeoutError)
    error.operation.read?.should be_true
    error.transferred.should eq(2)
    error.expected.should eq(4)
    buffer[0, 2].should eq(port.received[0, 2])
  end

  it "does not retry after the timeout budget expires" do
    port = TransferPort.new([1], 120.milliseconds)
    error = expect_raises(SerialPort::TransferTimeoutError, "1 of 4 bytes") do
      port.write_fully(Bytes[1, 2, 3, 4], 100.milliseconds)
    end
    error.operation.write?.should be_true
    error.transferred.should eq(1)
    error.expected.should eq(4)
    port.timeouts.size.should eq(1)
    port.written.should eq([1_u8])
  end

  it "rejects a zero-progress transfer without a timeout instead of spinning" do
    port = TransferPort.new([1, 0])
    expect_raises(IO::Error, "1 of 2 bytes") do
      port.write_fully(Bytes[1, 2])
    end
    port.written.should eq([1_u8])
  end

  it "validates the timeout even for an empty transfer" do
    port = TransferPort.new(Array(Int32).new)
    port.read_fully(Bytes.empty).should eq(0)
    port.write_fully("").should eq(0)
    expect_raises(ArgumentError) { port.read_fully(Bytes.empty, Time::Span::ZERO) }
    expect_raises(ArgumentError) { port.write_fully("", -1.nanosecond) }
    expect_raises(ArgumentError) { port.write_fully("", UInt32::MAX.milliseconds + 1.nanosecond) }
    port.timeouts.should be_empty
  end

  it "rejects nonempty read-only buffers" do
    port = TransferPort.new(Array(Int32).new)
    expect_raises(ArgumentError) { port.read_fully("abc".to_slice) }
    port.timeouts.should be_empty
  end
end
