require "./support/timeout_trace"

# A short blocking transfer signals timeout, not a request to retry.
private class TransferPort < TestPort
  getter received : Bytes = Bytes[0x01, 0x02, 0x03, 0x04]
  getter written = Array(UInt8).new
  getter timeouts = Array(Time::Span?).new
  getter allocated_buffer = Bytes.empty
  property read_error : Exception?
  property write_error : Exception?

  def initialize(@count : Int32)
    super()
    open
  end

  def read_up_to(buffer : Bytes, timeout : Time::Span? = nil) : Int32
    timeouts << timeout
    if error = read_error
      raise error
    end
    buffer.copy_from(received[0, @count])
    @count
  end

  def read_up_to(count : Int32, timeout : Time::Span? = nil) : Bytes
    @allocated_buffer = Bytes.new(count)
    allocated_buffer[0, read_up_to(allocated_buffer, timeout)]
  end

  def read_some(count : Int32, timeout : Time::Span? = nil) : Bytes
    read_up_to(count, timeout)
  end

  def write_up_to(data : String | Bytes, timeout : Time::Span? = nil) : Int32
    timeouts << timeout
    if error = write_error
      raise error
    end
    written.concat(data.to_slice[0, @count])
    @count
  end
end

describe SerialPort::Port do
  it "checks port state only for nonempty transfers" do
    port = TestPort.new
    port.read_fully(Bytes.empty).should eq(0)
    port.read_fully(0).should be_empty
    port.write_fully("").should eq(0)
    expect_raises(SerialPort::ClosedError) { port.read_fully(Bytes.new(1), 1.nanosecond) }
    expect_raises(SerialPort::ClosedError) { port.read_fully(1, 1.nanosecond) }
    expect_raises(SerialPort::ClosedError) { port.write_fully("A", 1.nanosecond) }
  end

  it "reports the same prefix for allocating and caller-buffer exact reads" do
    port = TransferPort.new(2)
    buffer = Bytes.new(4, 0xff_u8)
    allocated = expect_raises(SerialPort::TransferTimeoutError) { port.read_fully(4, 1.second) }
    borrowed = expect_raises(SerialPort::TransferTimeoutError) { port.read_fully(buffer, 1.second) }
    borrowed.transferred.should eq(allocated.transferred)
    borrowed.partial.should be_nil
    buffer[0, borrowed.transferred].should eq(allocated.partial)
    buffer[borrowed.transferred..].should eq(Bytes[0xff, 0xff])
  end

  it "returns an allocated exact read without copying a complete result" do
    port = TransferPort.new(4)
    data = port.read_fully(4, 1.second)
    data.should eq(port.received)
    data.to_unsafe.should eq(port.allocated_buffer.to_unsafe)
    port.timeouts.should eq([1.second])
  end

  it "retains an independent copy of the received prefix on an allocating read timeout" do
    port = TransferPort.new(2)
    error = expect_raises(SerialPort::TransferTimeoutError, "2 of 1024 bytes") do
      port.read_fully(1024, 1.second)
    end
    error.operation.read?.should be_true
    error.transferred.should eq(2)
    error.progress?.should be_true
    error.expected.should eq(1024)
    error.read?.should be_true
    error.write?.should be_false
    error.remaining.should eq(1022)
    partial = error.partial.should_not be_nil
    partial.should eq(Bytes[1, 2])
    partial.to_unsafe.should_not eq(port.allocated_buffer.to_unsafe)
    port.timeouts.should eq([1.second])
  end

  it "reports an empty partial result for an allocating read timeout before any bytes" do
    port = TransferPort.new(0)
    error = expect_raises(SerialPort::TransferTimeoutError) { port.read_fully(4, 1.second) }
    error.partial.should_not(be_nil).should be_empty
    error.transferred.should eq(0)
    error.progress?.should be_false
    error.expected.should eq(4)
    port.timeouts.should eq([1.second])
  end

  it "does not report a timeout for a short indefinite allocating read" do
    port = TransferPort.new(1)
    error = expect_raises(SerialPort::IncompleteTransferError, "1 of 2 bytes") { port.read_fully(2) }
    error.should be_a(IO::Error)
    error.should_not be_a(IO::TimeoutError)
    error.read?.should be_true
    error.remaining.should eq(1)
    port.allocated_buffer.fill(0_u8)
    error.partial.should eq(Bytes[1])
    port.timeouts.should eq([nil])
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
    error.progress?.should be_true
    error.expected.should eq(4)
    error.partial.should be_nil
    buffer.should eq(Bytes[1, 2, 255, 255])
    port.timeouts.should eq([1.second])
  end

  it "leaves an indefinite short read in the caller's buffer without retaining a copy" do
    port = TransferPort.new(2)
    buffer = Bytes.new(4, 255_u8)
    error = expect_raises(SerialPort::IncompleteTransferError, "2 of 4 bytes") do
      port.read_fully(buffer)
    end
    error.read?.should be_true
    error.transferred.should eq(2)
    error.expected.should eq(4)
    error.partial.should be_nil
    buffer.should eq(Bytes[1, 2, 255, 255])
    port.timeouts.should eq([nil])
  end

  it "reports accepted bytes without retrying a short write" do
    port = TransferPort.new(1)
    error = expect_raises(SerialPort::TransferTimeoutError, "1 of 4 bytes") do
      port.write_fully("\0éA", 100.milliseconds)
    end
    error.operation.write?.should be_true
    error.transferred.should eq(1)
    error.progress?.should be_true
    error.write?.should be_true
    error.read?.should be_false
    error.remaining.should eq(3)
    error.expected.should eq(4)
    error.partial.should be_nil
    port.timeouts.should eq([100.milliseconds])
    port.written.should eq([0_u8])
  end

  it "reports a timeout before the first byte" do
    port = TransferPort.new(0)
    error = expect_raises(SerialPort::TransferTimeoutError) { port.read_fully(Bytes.new(2), 1.second) }
    error.transferred.should eq(0)
    error.progress?.should be_false
    error.expected.should eq(2)
  end

  it "does not report a timeout for an unexpected short indefinite transfer" do
    port = TransferPort.new(1)
    error = expect_raises(SerialPort::IncompleteTransferError, "1 of 2 bytes") { port.write_fully(Bytes[1, 2]) }
    error.should_not be_a(IO::TimeoutError)
    error.should be_a(SerialPort::TransferFailure)
    error.should be_a(SerialPort::Failure)
    error.write?.should be_true
    error.transferred.should eq(1)
    error.partial.should be_nil
    port.timeouts.should eq([nil])
  end

  it "validates the timeout even for an empty transfer" do
    port = TestPort.new
    expect_raises(ArgumentError) { port.read_fully(Bytes.empty, Time::Span::ZERO) }
    expect_raises(ArgumentError) { port.read_fully(0, Time::Span::ZERO) }
    expect_raises(ArgumentError) { port.read_fully(0, -1.nanosecond) }
    expect_raises(ArgumentError) { port.read_fully(0, UInt32::MAX.milliseconds + 1.nanosecond) }
    expect_raises(ArgumentError) { port.write_fully("", -1.nanosecond) }
    expect_raises(ArgumentError) { port.write_fully("", UInt32::MAX.milliseconds + 1.nanosecond) }
  end

  it "rejects a negative allocating read count" do
    expect_raises(ArgumentError, "Negative byte count") { TestPort.new.read_fully(-1) }
  end

  it "rejects nonempty read-only buffers" do
    expect_raises(ArgumentError) { TestPort.new.read_fully("abc".to_slice) }
  end
end

describe SerialPort::Port, "allocating read counts" do
  {% for method in [:read_up_to, :read_some, :read_nonblock, :read_fully, :read_fully?] %}
    it "accepts integer widths for {{ method.id }} and validates counts before I/O" do
      port = TestPort.new
      {0_i8, 0_i16, 0_i64, 0_i128, 0_u8, 0_u16, 0_u32, 0_u64, 0_u128}.each do |count|
        port.{{ method.id }}(count).should eq(Bytes.empty)
      end
      expect_raises(SerialPort::ClosedError) { port.{{ method.id }}(1_u32) }
      expect_raises(SerialPort::ClosedError) { port.{{ method.id }}(Int32::MAX.to_u128) }
      expect_raises(ArgumentError, "Negative byte count") { port.{{ method.id }}(-1_i64) }
      expect_raises(ArgumentError, "Negative byte count") { port.{{ method.id }}(Int128::MIN) }
      expect_raises(ArgumentError, "Byte count exceeds Int32") { port.{{ method.id }}(Int32::MAX.to_i64 + 1) }
      expect_raises(ArgumentError, "Byte count exceeds Int32") { port.{{ method.id }}(UInt128::MAX) }
    end
  {% end %}

  {% for method in [:read_up_to, :read_some, :read_fully, :read_fully?] %}
    it "converts the timeout once for any integer count in {{ method.id }}" do
      port = TestPort.new
      {0_i8, 0_i16, 0_i32, 0_i64, 0_i128, 0_u8, 0_u16, 0_u32, 0_u64, 0_u128}.each do |count|
        {nil, 1.nanosecond, 1.second}.each do |timeout|
          before = SerialPort::Timeout.conversions
          port.{{ method.id }}(count, timeout).should eq(Bytes.empty)
          SerialPort::Timeout.conversions.should eq(before + 1)
        end
      end
    end

    it "validates without converting the timeout before a wide count in {{ method.id }}" do
      port = TestPort.new
      before = SerialPort::Timeout.conversions
      expect_raises(ArgumentError, "Zero timeout") { port.{{ method.id }}(UInt128::MAX, Time::Span::ZERO) }
      expect_raises(ArgumentError, "Negative timeout") { port.{{ method.id }}(-1_i64, -1.nanosecond) }
      expect_raises(ArgumentError, "Byte count exceeds Int32") { port.{{ method.id }}(UInt128::MAX, 1.second) }
      expect_raises(ArgumentError, "Negative byte count") { port.{{ method.id }}(-1_i64, nil) }
      SerialPort::Timeout.conversions.should eq(before)
    end
  {% end %}

  it "applies the readiness limit after rounding even when narrowing an integer count" do
    port = TestPort.new
    max = UInt32::MAX.milliseconds
    port.read_some(0_u32, max - 1.millisecond).should be_empty
    {% if flag?(:win32) %}
      expect_raises(ArgumentError, "Timeout rounds to Windows MAXDWORD") { port.read_some(0_u32, max) }
      expect_raises(ArgumentError, "Timeout rounds to Windows MAXDWORD") { port.read_some(UInt128::MAX, max - 1.nanosecond) }
    {% else %}
      port.read_some(0_u32, max).should be_empty
      expect_raises(ArgumentError, "Byte count exceeds Int32") { port.read_some(UInt128::MAX, max - 1.nanosecond) }
    {% end %}
    port.read_up_to(0_u32, max).should be_empty
    expect_raises(ArgumentError, "Byte count exceeds Int32") { port.read_up_to(UInt128::MAX, max) }
  end

  it "delegates wide allocating reads to the Int32 overload" do
    port = TransferPort.new(2)
    port.read_up_to(4_u16, 1.second).should eq(Bytes[1, 2])
    port.read_some(4_u32, 1.second).should eq(Bytes[1, 2])
    port.timeouts.should eq([1.second, 1.second])
  end

  it "delegates wide exact reads to the Int32 transfer without retries or extra copies" do
    port = TransferPort.new(2)
    data = port.read_fully(2_u16, 1.second)
    data.to_unsafe.should eq(port.allocated_buffer.to_unsafe)
    data.should eq(Bytes[1, 2])

    error = expect_raises(SerialPort::TransferTimeoutError) { port.read_fully?(4_u32, 1.second) }
    error.expected.should eq(4)
    error.transferred.should eq(2)
    error.partial.should eq(Bytes[1, 2])
    port.timeouts.should eq([1.second, 1.second])

    empty = TransferPort.new(0)
    empty.read_fully?(1_u64, 1.second).should be_nil
    empty.timeouts.should eq([1.second])
  end
end

describe SerialPort::Port, "#write_fully?" do
  it "writes a full string or slice and reports success in bytes" do
    data = "\0éA"
    port = TransferPort.new(4)
    port.write_fully?(data, 1.second).should be_true
    port.write_fully?(data.to_slice).should be_true
    port.written.should eq(data.bytes + data.bytes)
    port.timeouts.should eq([1.second, nil])
  end

  it "returns false only on zero-progress finite timeout and does not retry" do
    port = TransferPort.new(0)
    port.write_fully?("A", 1.second).should be_false
    error = expect_raises(SerialPort::TransferTimeoutError) { port.write_fully("A", 1.second) }
    error.transferred.should eq(0)
    error.expected.should eq(1)
    error.partial.should be_nil
    error = expect_raises(SerialPort::IncompleteTransferError) { port.write_fully?(Bytes[1]) }
    error.transferred.should eq(0)
    error.expected.should eq(1)
    port.timeouts.should eq([1.second, 1.second, nil])
    port.written.should be_empty
  end

  it "raises on partial progress for both finite and indefinite waits" do
    port = TransferPort.new(1)
    error = expect_raises(SerialPort::TransferTimeoutError) { port.write_fully?("é", 1.second) }
    error.write?.should be_true
    error.transferred.should eq(1)
    error.expected.should eq(2)
    error.partial.should be_nil
    error = expect_raises(SerialPort::IncompleteTransferError) { port.write_fully?(Bytes[1, 2]) }
    error.transferred.should eq(1)
    error.expected.should eq(2)
    port.timeouts.should eq([1.second, nil])
    port.written.should eq([0xc3_u8, 1_u8])
  end

  it "reports empty writes as success without checking port state" do
    port = TestPort.new
    port.write_fully?("").should be_true
    port.write_fully?(Bytes.empty, 1.second).should be_true
    expect_raises(ArgumentError) { port.write_fully?("", Time::Span::ZERO) }
    expect_raises(ArgumentError) { port.write_fully?(Bytes.empty, -1.nanosecond) }
    expect_raises(ArgumentError) { port.write_fully?("", UInt32::MAX.milliseconds + 1.nanosecond) }
    expect_raises(SerialPort::ClosedError) { port.write_fully?("A", 1.second) }
  end

  it "propagates native failures without retrying" do
    port = TransferPort.new(1)
    error = SerialPort::OSError.new("Disconnected", 5)
    port.write_error = error
    expect_raises(SerialPort::OSError) { port.write_fully?("A", 1.second) }.should be(error)
    expect_raises(SerialPort::OSError) { port.write_fully("A", 1.second) }.should be(error)
    port.timeouts.should eq([1.second, 1.second])
    port.written.should be_empty
  end
end

describe SerialPort::Port, "#read_fully?" do
  it "returns complete data without copying an allocated result" do
    port = TransferPort.new(4)
    data = port.read_fully?(4, 1.second).should_not be_nil
    data.should eq(port.received)
    data.to_unsafe.should eq(port.allocated_buffer.to_unsafe)
    buffer = Bytes.new(4)
    port.read_fully?(buffer).should eq(4)
    buffer.should eq(port.received)
    port.timeouts.should eq([1.second, nil])
  end

  it "returns nil only on zero-progress finite timeout and does not retry" do
    port = TransferPort.new(0)
    buffer = Bytes.new(4, 0xff_u8)
    port.read_fully?(4, 1.second).should be_nil
    port.read_fully?(buffer, 1.second).should be_nil
    buffer.should eq(Bytes[0xff, 0xff, 0xff, 0xff])
    port.timeouts.should eq([1.second, 1.second])
  end

  it "raises on partial input after a finite wait and retains the received prefix" do
    port = TransferPort.new(2)
    allocated = expect_raises(SerialPort::TransferTimeoutError) { port.read_fully?(1024, 1.second) }
    allocated.read?.should be_true
    allocated.transferred.should eq(2)
    allocated.expected.should eq(1024)
    partial = allocated.partial.should_not be_nil
    partial.should eq(Bytes[1, 2])
    partial.to_unsafe.should_not eq(port.allocated_buffer.to_unsafe)
    port.allocated_buffer.fill(0_u8)
    partial.should eq(Bytes[1, 2])
    buffer = Bytes.new(4, 0xff_u8)
    borrowed = expect_raises(SerialPort::TransferTimeoutError) { port.read_fully?(buffer, 1.second) }
    borrowed.read?.should be_true
    borrowed.transferred.should eq(2)
    borrowed.expected.should eq(4)
    borrowed.partial.should be_nil
    buffer.should eq(Bytes[1, 2, 0xff, 0xff])
    port.timeouts.should eq([1.second, 1.second])
  end

  it "raises for both empty and partial indefinite reads" do
    [0, 1].each do |count|
      port = TransferPort.new(count)
      allocated = expect_raises(SerialPort::IncompleteTransferError) { port.read_fully?(2) }
      allocated.read?.should be_true
      allocated.transferred.should eq(count)
      allocated.expected.should eq(2)
      allocated.partial.should eq(port.received[0, count])
      buffer = Bytes.new(2, 0xff_u8)
      borrowed = expect_raises(SerialPort::IncompleteTransferError) { port.read_fully?(buffer) }
      borrowed.read?.should be_true
      borrowed.transferred.should eq(count)
      borrowed.expected.should eq(2)
      borrowed.partial.should be_nil
      buffer[0, count].should eq(allocated.partial)
      buffer[count..].should eq(Bytes.new(2 - count, 0xff_u8))
      port.timeouts.should eq([nil, nil])
    end
  end

  it "reports an empty request as success without checking port state" do
    port = TestPort.new
    port.read_fully?(0, 1.second).should_not(be_nil).should be_empty
    port.read_fully?(Bytes.empty, 1.second).should eq(0)
    expect_raises(ArgumentError) { port.read_fully?(0, Time::Span::ZERO) }
    expect_raises(ArgumentError) { port.read_fully?(Bytes.empty, -1.nanosecond) }
    expect_raises(ArgumentError) { port.read_fully?(0, UInt32::MAX.milliseconds + 1.nanosecond) }
    expect_raises(ArgumentError, "Negative byte count") { port.read_fully?(-1) }
    expect_raises(ArgumentError, "Read-only buffer") { port.read_fully?("A".to_slice) }
    expect_raises(SerialPort::ClosedError) { port.read_fully?(1, 1.second) }
    expect_raises(SerialPort::ClosedError) { port.read_fully?(Bytes.new(1), 1.second) }
  end

  it "propagates native failures without retrying" do
    port = TransferPort.new(0)
    error = SerialPort::OSError.new("Disconnected", 5)
    port.read_error = error
    expect_raises(SerialPort::OSError) { port.read_fully?(1, 1.second) }.should be(error)
    expect_raises(SerialPort::OSError) { port.read_fully?(Bytes.new(1), 1.second) }.should be(error)
    expect_raises(SerialPort::OSError) { port.read_fully(1, 1.second) }.should be(error)
    expect_raises(SerialPort::OSError) { port.read_fully(Bytes.new(1), 1.second) }.should be(error)
    port.timeouts.should eq([1.second, 1.second, 1.second, 1.second])
  end
end
