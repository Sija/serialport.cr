require "./spec_helper"

private class ByteTransferPort < TestPort
  property received : UInt8? = nil
  property read_error : Exception?
  property write_error : Exception?
  property? accepts_write = true
  getter read_timeouts = [] of Time::Span?
  getter write_timeouts = [] of Time::Span?
  getter written = [] of UInt8
  getter nonblocking_reads = 0
  getter nonblocking_writes = 0

  def initialize
    super
    open
  end

  def read_up_to(buffer : Bytes, timeout : Time::Span? = nil) : Int32
    read_timeouts << timeout
    if error = read_error
      raise error
    end
    read_one(buffer)
  end

  def read_nonblock(buffer : Bytes) : Int32
    @nonblocking_reads += 1
    read_one(buffer)
  end

  def write_up_to(data : String | Bytes, timeout : Time::Span? = nil) : Int32
    write_timeouts << timeout
    write_one(data)
  end

  def write_nonblock(data : String | Bytes) : Int32
    @nonblocking_writes += 1
    write_one(data)
  end

  private def write_one(data : String | Bytes) : Int32
    data.bytesize.should eq(1)
    if error = write_error
      raise error
    end
    return 0 unless accepts_write?
    written << data.to_slice[0]
    1
  end

  private def read_one(buffer : Bytes) : Int32
    buffer.size.should eq(1)
    if byte = received
      buffer[0] = byte
      1
    else
      0
    end
  end
end

describe SerialPort::Port, "single-byte transfers" do
  it "reads one raw byte with the requested timeout" do
    port = ByteTransferPort.new
    port.received = 0_u8
    port.read_byte(timeout: 100.milliseconds).should eq(0_u8)
    port.received = 255_u8
    port.read_byte.should eq(255_u8)
    port.read_timeouts.should eq([100.milliseconds, nil])
  end

  it "raises on exact byte read timeout without retrying" do
    port = ByteTransferPort.new
    error = expect_raises(SerialPort::TransferTimeoutError) { port.read_byte(1.second) }
    error.read?.should be_true
    error.transferred.should eq(0)
    error.expected.should eq(1)
    error.partial.should_not(be_nil).should be_empty
    port.read_timeouts.should eq([1.second])
  end

  it "returns an optional byte after one finite wait" do
    port = ByteTransferPort.new
    port.read_byte?(timeout: 100.milliseconds).should be_nil
    port.received = 0_u8
    port.read_byte?(100.milliseconds).should eq(0_u8)
    port.received = 255_u8
    port.read_byte?.should eq(255_u8)
    port.read_timeouts.should eq([100.milliseconds, 100.milliseconds, nil])
    port.nonblocking_reads.should eq(0)
  end

  it "rejects a short indefinite optional byte read" do
    port = ByteTransferPort.new
    error = expect_raises(SerialPort::IncompleteTransferError) { port.read_byte? }
    error.read?.should be_true
    error.transferred.should eq(0)
    error.expected.should eq(1)
    error.partial.should_not(be_nil).should be_empty
    port.read_timeouts.should eq([nil])
  end

  it "does not swallow native errors from an optional byte read" do
    port = ByteTransferPort.new
    error = SerialPort::OSError.new("Disconnected", 5)
    port.read_error = error
    expect_raises(SerialPort::OSError) { port.read_byte?(1.second) }.should be(error)
    port.read_timeouts.should eq([1.second])
  end

  it "returns nil only when no byte is immediately available" do
    port = ByteTransferPort.new
    port.read_byte_nonblock.should be_nil
    port.received = 0_u8
    port.read_byte_nonblock.should eq(0_u8)
    port.received = 255_u8
    port.read_byte_nonblock.should eq(255_u8)
    port.nonblocking_reads.should eq(3)
    port.read_timeouts.should be_empty
  end

  it "reports whether one byte was immediately accepted without retrying" do
    port = ByteTransferPort.new
    port.accepts_write = false
    port.write_byte_nonblock(1_u8).should be_false
    port.accepts_write = true
    port.write_byte_nonblock(0_u8).should be_true
    port.write_byte_nonblock(255_u8).should be_true
    port.written.should eq([0_u8, 255_u8])
    port.nonblocking_writes.should eq(3)
    port.write_timeouts.should be_empty
  end

  it "propagates native failures from a nonblocking byte write" do
    port = ByteTransferPort.new
    error = SerialPort::OSError.new("Disconnected", 5)
    port.write_error = error
    expect_raises(SerialPort::OSError) { port.write_byte_nonblock(1_u8) }.should be(error)
    port.nonblocking_writes.should eq(1)
    port.written.should be_empty
    port.write_timeouts.should be_empty
  end

  it "returns false only when a finite write timeout accepts no byte" do
    port = ByteTransferPort.new
    port.accepts_write = false
    port.write_byte?(1_u8, timeout: 100.milliseconds).should be_false
    port.accepts_write = true
    port.write_byte?(0_u8, 100.milliseconds).should be_true
    port.write_byte?(255_u8).should be_true
    port.written.should eq([0_u8, 255_u8])
    port.write_timeouts.should eq([100.milliseconds, 100.milliseconds, nil])
    port.nonblocking_writes.should eq(0)
  end

  it "raises for an incomplete indefinite optional byte write" do
    port = ByteTransferPort.new
    port.accepts_write = false
    error = expect_raises(SerialPort::IncompleteTransferError) { port.write_byte?(1_u8) }
    error.write?.should be_true
    error.transferred.should eq(0)
    error.expected.should eq(1)
    error.partial.should be_nil
    port.write_timeouts.should eq([nil])
    port.written.should be_empty
  end

  it "propagates native failures from an optional byte write" do
    port = ByteTransferPort.new
    error = SerialPort::OSError.new("Disconnected", 5)
    port.write_error = error
    expect_raises(SerialPort::OSError) { port.write_byte?(1_u8, 1.second) }.should be(error)
    port.write_timeouts.should eq([1.second])
    port.written.should be_empty
  end

  it "writes exactly one raw byte and returns nil" do
    port = ByteTransferPort.new
    port.write_byte(0_u8, timeout: 1.second).should be_nil
    port.write_byte(255_u8).should be_nil
    port.written.should eq([0_u8, 255_u8])
    port.write_timeouts.should eq([1.second, nil])
  end

  it "raises on exact byte write timeout without retrying" do
    port = ByteTransferPort.new
    port.accepts_write = false
    error = expect_raises(SerialPort::TransferTimeoutError) { port.write_byte(1_u8, 1.second) }
    error.write?.should be_true
    error.transferred.should eq(0)
    error.expected.should eq(1)
    port.write_timeouts.should eq([1.second])
    port.written.should be_empty
  end

  it "preserves timeout validation and requires an open connection" do
    port = TestPort.new
    expect_raises(ArgumentError, "Zero timeout") { port.read_byte(Time::Span::ZERO) }
    expect_raises(ArgumentError, "Negative timeout") { port.write_byte(1_u8, -1.millisecond) }
    expect_raises(ArgumentError, "Zero timeout") { port.read_byte?(Time::Span::ZERO) }
    expect_raises(ArgumentError, "Negative timeout") { port.read_byte?(-1.millisecond) }
    expect_raises(SerialPort::ClosedError) { port.read_byte }
    expect_raises(SerialPort::ClosedError) { port.read_byte? }
    expect_raises(SerialPort::ClosedError) { port.read_byte?(1.second) }
    expect_raises(SerialPort::ClosedError) { port.read_byte_nonblock }
    expect_raises(SerialPort::ClosedError) { port.write_byte(1_u8) }
    expect_raises(SerialPort::ClosedError) { port.write_byte_nonblock(1_u8) }
    expect_raises(ArgumentError, "Zero timeout") { port.write_byte?(1_u8, Time::Span::ZERO) }
    expect_raises(ArgumentError, "Negative timeout") { port.write_byte?(1_u8, -1.millisecond) }
    expect_raises(SerialPort::ClosedError) { port.write_byte?(1_u8) }
    expect_raises(SerialPort::ClosedError) { port.write_byte?(1_u8, 1.second) }
  end

  it "does not report a timeout for incomplete indefinite transfers" do
    port = ByteTransferPort.new
    error = expect_raises(SerialPort::IncompleteTransferError, "0 of 1 bytes") { port.read_byte }
    error.should_not be_a(IO::TimeoutError)
    error.partial.should_not(be_nil).should be_empty
    port.accepts_write = false
    expect_raises(IO::Error, "0 of 1 bytes") { port.write_byte(1_u8) }.should_not be_a(IO::TimeoutError)
  end

  it "validates byte writes before dispatching to an overridden raw transfer" do
    port = ByteTransferPort.new
    port.close
    port.open(:read)

    expect_raises(ArgumentError, "Zero timeout") { port.write_byte?(1_u8, Time::Span::ZERO) }
    expect_raises(SerialPort::InvalidStateError, "not writable") { port.write_byte(1_u8) }
    expect_raises(SerialPort::InvalidStateError, "not writable") { port.write_byte?(1_u8) }
    port.close
    expect_raises(SerialPort::ClosedError) { port.write_byte?(1_u8) }
    port.write_timeouts.should be_empty
    port.written.should be_empty
  end
end
