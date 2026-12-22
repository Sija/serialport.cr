require "./spec_helper"

private class BoundaryPort < TestPort
  record Call, operation : Symbol, size : Int32, timeout_ms : UInt32?

  getter calls = [] of Call
  getter handle_queries = 0
  getter written = Bytes.empty
  property received : Bytes = Bytes[0x01, 0x02]
  property result = 2

  {% if flag?(:unix) %}
    private def native_get_handle(result : Handle*) : SerialPort::ReturnCode
      @handle_queries += 1
      result.value = 0
      SerialPort::ReturnCode::Ok
    end
  {% end %}

  private def transfer_read(operation : Symbol, ptr : UInt8*, size : LibC::SizeT, timeout_ms : UInt32?) : Int32
    @calls << Call.new(operation, size.to_i, timeout_ms)
    # An impossible native count can be injected without writing past either
    # buffer: the wrapper should reject the returned count independently.
    if result.positive? && result <= size && result <= received.size
      ptr.copy_from(received.to_unsafe, result)
    end
    result
  end

  private def transfer_write(operation : Symbol, ptr : UInt8*, size : LibC::SizeT, timeout_ms : UInt32?) : Int32
    @calls << Call.new(operation, size.to_i, timeout_ms)
    @written = Slice.new(ptr, size.to_i).dup
    result
  end

  private def native_blocking_read(ptr, size, ms)
    transfer_read(:read_up_to, ptr, size, ms)
  end

  private def native_blocking_read_next(ptr, size, ms)
    transfer_read(:read_some, ptr, size, ms)
  end

  private def native_nonblocking_read(ptr, size)
    transfer_read(:read_nonblock, ptr, size, nil)
  end

  private def native_blocking_write(ptr, size, ms)
    transfer_write(:write_up_to, ptr, size, ms)
  end

  private def native_nonblocking_write(ptr, size)
    transfer_write(:write_nonblock, ptr, size, nil)
  end
end

describe SerialPort::Port, "native transfer boundary" do
  # POSIX transfers use nonblocking native calls between event loop waits.
  # See cooperative_io_spec.cr for their boundary behavior.
  {% unless flag?(:unix) %}
    it "passes requested lengths and rounded timeouts and returns only received bytes" do
      port = BoundaryPort.new
      port.open(:read)

      port.read_up_to(4, 1.millisecond + 1.nanosecond).should eq(Bytes[1, 2])
      port.read_some(8, 1.nanosecond).should eq(Bytes[1, 2])
      port.read_nonblock(16).should eq(Bytes[1, 2])
      port.calls.should eq([
        BoundaryPort::Call.new(:read_up_to, 4, 2_u32),
        BoundaryPort::Call.new(:read_some, 8, 1_u32),
        BoundaryPort::Call.new(:read_nonblock, 16, nil),
      ])
    end

    it "returns canonical empty slices after no-progress reads" do
      port = BoundaryPort.new
      port.open(:read)
      port.result = 0
      {% for method in [:read_up_to, :read_some, :read_nonblock] %}
        result = port.{{ method.id }}(8192)
        result.should be_empty
        result.to_unsafe.should eq(Bytes.empty.to_unsafe)
      {% end %}
      port.calls.size.should eq(3)
    end

    it "updates only the received prefix of a caller buffer" do
      port = BoundaryPort.new
      port.open(:read)
      {% for method in [:read_up_to, :read_some, :read_nonblock] %}
        buffer = Bytes.new(4, 255_u8)
        count = port.{{ method.id }}(buffer) do |prefix|
          prefix.to_unsafe.should eq(buffer.to_unsafe)
          prefix.should eq(Bytes[1, 2])
        end
        count.should eq(2)
        buffer.should eq(Bytes[1, 2, 255, 255])
        port.calls.last.size.should eq(4)
      {% end %}
      port.result = 0
      buffer = Bytes.new(4, 255_u8)
      port.read_some(buffer) { fail "Unexpected prefix" }.should eq(0)
      buffer.should eq(Bytes[255, 255, 255, 255])
    end

    it "passes binary strings and slices by byte length and preserves short write counts" do
      port = BoundaryPort.new
      port.open(:write)
      port.write_up_to("\0é", 2.milliseconds + 1.nanosecond).should eq(2)
      port.written.should eq(Bytes[0, 0xc3, 0xa9])
      port.calls.last.should eq(BoundaryPort::Call.new(:write_up_to, 3, 3_u32))
      port.write_nonblock(Bytes[0, 255, 7]).should eq(2)
      port.written.should eq(Bytes[0, 255, 7])
      port.calls.last.should eq(BoundaryPort::Call.new(:write_nonblock, 3, nil))
    end
  {% end %}

  it "translates native errors at the actual transfer boundary" do
    port = BoundaryPort.new
    port.open
    port.result = SerialPort::ReturnCode::ErrSupp.value
    expect_raises(SerialPort::NotSupportedError) { port.read_up_to(4) }
    expect_raises(SerialPort::NotSupportedError) { port.read_some(Bytes.new(4)) }
    expect_raises(SerialPort::NotSupportedError) { port.read_nonblock(4) }
    expect_raises(SerialPort::NotSupportedError) { port.write_up_to("abc") }
    expect_raises(SerialPort::NotSupportedError) { port.write_nonblock("abc") }
    port.calls.size.should eq(5)
  end

  it "rejects oversized successful native counts for reads before returning or yielding" do
    port = BoundaryPort.new
    port.open(:read)
    port.result = 5
    buffer = Bytes.new(4, 255_u8)
    message = "Transfer returned 5 bytes for a 4-byte request"

    {% for method in [:read_up_to, :read_some, :read_nonblock] %}
      expect_raises(SerialPort::Error, message) { port.{{ method.id }}(4) }
      expect_raises(SerialPort::Error, message) { port.{{ method.id }}(buffer) }
      expect_raises(SerialPort::Error, message) do
        port.{{ method.id }}(buffer) { fail "Unexpected prefix" }
      end
    {% end %}
    expect_raises(SerialPort::Error, message) { port.read_fully(buffer, 1.second) }
    expect_raises(SerialPort::Error, message) { port.read_fully?(4) }
    buffer.should eq(Bytes[255, 255, 255, 255])
  end

  it "rejects oversized native write counts, comparing lengths in bytes" do
    port = BoundaryPort.new
    port.open(:write)
    port.result = 5
    message = "Transfer returned 5 bytes for a 4-byte request"
    {"éé", Bytes[1, 2, 3, 4]}.each do |data|
      {% for method in [:write_up_to, :write_nonblock, :write_fully, :write_fully?] %}
        expect_raises(SerialPort::Error, message) { port.{{ method.id }}(data) }
      {% end %}
    end
  end
end

describe SerialPort::Port, "access modes" do
  it "rejects input operations on a write-only port before native calls" do
    port = BoundaryPort.new
    port.open(:write)
    {% for method in [:read_up_to, :read_some, :read_nonblock, :read_fully, :read_fully?, :read_available] %}
      expect_raises(SerialPort::InvalidStateError, "not readable") { port.{{ method.id }}(4) }
      expect_raises(SerialPort::InvalidStateError, "not readable") { port.{{ method.id }}(Bytes.new(4)) }
    {% end %}
    expect_raises(SerialPort::InvalidStateError, "not readable") { port.bytes_available }
    expect_raises(SerialPort::InvalidStateError, "not readable") { port.discard(:input) }
    expect_raises(SerialPort::InvalidStateError, "not readable") { port.discard(:both) }
    expect_raises(SerialPort::InvalidStateError, "not readable") { port.wait(:rx_ready, 1.millisecond) }
    port.calls.should be_empty
    port.handle_queries.should eq(0)
  end

  it "rejects output operations on a read-only port before native calls" do
    port = BoundaryPort.new
    port.open(:read)
    {% for method in [:write_up_to, :write_nonblock, :write_fully, :write_fully?] %}
      expect_raises(SerialPort::InvalidStateError, "not writable") { port.{{ method.id }}("abc") }
      expect_raises(SerialPort::InvalidStateError, "not writable") { port.{{ method.id }}(Bytes[42]) }
    {% end %}
    expect_raises(SerialPort::InvalidStateError, "not writable") { port.bytes_to_write }
    expect_raises(SerialPort::InvalidStateError, "not writable") { port.discard(:output) }
    expect_raises(SerialPort::InvalidStateError, "not writable") { port.discard(:both) }
    expect_raises(SerialPort::InvalidStateError, "not writable") { port.drain }
    expect_raises(SerialPort::InvalidStateError, "not writable") { port.wait(:tx_ready, 1.millisecond) }
    port.calls.should be_empty
    port.handle_queries.should eq(0)
  end

  it "preserves argument validation and empty transfers with incompatible access modes" do
    port = BoundaryPort.new
    port.open(:write)
    port.read_up_to(0).should be_empty
    port.read_some(Bytes.empty).should eq(0)
    port.read_nonblock(0).should be_empty
    port.read_available(0).should be_empty
    port.read_available(Bytes.empty).should eq(0)
    expect_raises(ArgumentError, "Negative byte count") { port.read_up_to(-1) }
    expect_raises(ArgumentError, "Zero timeout") { port.read_up_to(-1, Time::Span::ZERO) }
    expect_raises(ArgumentError, "Read-only buffer") { port.read_nonblock("a".to_slice) }
    expect_raises(ArgumentError, "Read-only buffer") { port.read_available("a".to_slice) }
    expect_raises(ArgumentError, "Invalid event selection") { port.wait(:none) }
    expect_raises(ArgumentError, "Zero timeout") { port.wait(:rx_ready, Time::Span::ZERO) }
    expect_raises(ArgumentError, "Invalid buffer selection") { port.discard(:none) }
    port.close
    port.open(:read)
    port.write_up_to("").should eq(0)
    port.write_nonblock(Bytes.empty).should eq(0)
    expect_raises(ArgumentError, "Zero timeout") { port.write_up_to("", Time::Span::ZERO) }
    port.calls.should be_empty
    port.handle_queries.should eq(0)
  end
end
