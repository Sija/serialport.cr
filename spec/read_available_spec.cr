require "./spec_helper"

private class QueuedInputPort < TestPort
  getter queue_queries = 0
  getter read_counts = [] of Int32
  property queued : Int32 = 4
  property received : Bytes = Bytes[0x01, 0x02]

  def initialize
    super
    open
  end

  def bytes_available : Int32
    @queue_queries += 1
    queued
  end

  def read_nonblock(count : Int32) : Bytes
    read_counts << count
    received[0, Math.min(count, received.size)]
  end

  def read_nonblock(buffer : Bytes) : Int32
    data = read_nonblock(buffer.size)
    buffer.copy_from(data)
    data.size
  end
end

private class ReconnectingInputPort < QueuedInputPort
  def bytes_available : Int32
    count = super
    close
    open
    count
  end
end

describe SerialPort::Port, "#read_available" do
  it "never uses a queue snapshot to read from a replacement connection" do
    port = ReconnectingInputPort.new
    expect_raises(SerialPort::ClosedError) { port.read_available }
    expect_raises(SerialPort::ClosedError) { port.read_available(Bytes.new(4)) }
    port.read_counts.should be_empty
    port.open?.should be_true
  end

  it "reads at most the observed queue size once without waiting" do
    port = QueuedInputPort.new
    port.read_available.should eq(Bytes[1, 2])
    port.queue_queries.should eq(1)
    port.read_counts.should eq([4])
  end

  it "bounds the read by the caller's maximum" do
    port = QueuedInputPort.new
    port.read_available(max: 1).should eq(Bytes[1])
    port.read_counts.should eq([1])
    port.read_available(max: 8).should eq(Bytes[1, 2])
    port.read_counts.should eq([1, 4])
    port.queue_queries.should eq(2)
  end

  it "accepts signed and unsigned limits while preserving Int32 read dispatch" do
    port = QueuedInputPort.new
    port.read_available(max: 1_u16).should eq(Bytes[1])
    port.read_available(max: 8_i64).should eq(Bytes[1, 2])
    port.read_available(max: Int32::MAX.to_u128).should eq(Bytes[1, 2])
    port.read_nonblock(2_u32).should eq(Bytes[1, 2])
    [nil, 2_u32].each { |limit| port.read_available(max: limit).should eq(Bytes[1, 2]) }
    port.read_counts.should eq([1, 4, 4, 2, 4, 2])
    port.queue_queries.should eq(5)
  end

  it "rejects wide invalid limits and skips queue access for a zero unsigned limit" do
    port = QueuedInputPort.new
    port.read_available(max: 0_u32).should be_empty
    expect_raises(ArgumentError, "Negative byte limit") { port.read_available(max: -1_i64) }
    expect_raises(ArgumentError, "Negative byte limit") { port.read_available(max: Int128::MIN) }
    expect_raises(ArgumentError, "Byte limit exceeds Int32") { port.read_available(max: Int32::MAX.to_i64 + 1) }
    expect_raises(ArgumentError, "Byte limit exceeds Int32") { port.read_available(max: UInt128::MAX) }
    port.queue_queries.should eq(0)
    port.read_counts.should be_empty
  end

  it "returns an empty result without reading when the queue is empty" do
    port = QueuedInputPort.new
    port.queued = 0
    port.read_available.should be_empty
    port.queue_queries.should eq(1)
    port.read_counts.should be_empty
  end

  it "handles a queue that empties between observing and reading" do
    port = QueuedInputPort.new
    port.received = Bytes.empty
    port.read_available.should be_empty
    port.queue_queries.should eq(1)
    port.read_counts.should eq([4])
  end

  it "does no I/O for a zero limit and rejects negative limits before I/O" do
    port = QueuedInputPort.new
    port.read_available(max: 0).should be_empty
    expect_raises(ArgumentError, "Negative") { port.read_available(max: -1) }
    port.queue_queries.should eq(0)
    port.read_counts.should be_empty
  end

  it "reads into a caller buffer bounded by the queue and capacity" do
    port = QueuedInputPort.new
    port.received = Bytes[1, 2, 3, 4]
    buffer = Bytes.new(2)
    port.read_available(buffer).should eq(2)
    buffer.should eq(Bytes[1, 2])
    port.read_counts.should eq([2])

    port.queued = 1
    buffer.fill(0xff_u8)
    port.read_available(buffer).should eq(1)
    buffer.should eq(Bytes[1, 255])
    port.queue_queries.should eq(2)
    port.read_counts.should eq([2, 1])
  end

  it "yields the received prefix of a writable buffer and returns its count" do
    port = QueuedInputPort.new
    buffer = Bytes.new(8, 0xff_u8)
    yielded = 0
    count = port.read_available(buffer) do |bytes|
      yielded += 1
      bytes.should eq(Bytes[1, 2])
      bytes.to_unsafe.should eq(buffer.to_unsafe)
      bytes[1] = 3
      :ignored_result
    end
    yielded.should eq(1)
    count.should eq(2)
    buffer.should eq(Bytes[1, 3, 255, 255, 255, 255, 255, 255])
    port.queue_queries.should eq(1)
    port.read_counts.should eq([4])
  end

  it "does not yield on an empty queue or an empty result from a read" do
    port = QueuedInputPort.new
    buffer = Bytes.new(4)
    port.queued = 0
    port.read_available(buffer) { fail "Unexpected yield" }.should eq(0)
    port.read_counts.should be_empty
    port.queued = 4
    port.received = Bytes.empty
    port.read_available(buffer) { fail "Unexpected yield" }.should eq(0)
    port.queue_queries.should eq(2)
    port.read_counts.should eq([4])
  end

  it "does not query the queue for zero capacity or a read-only buffer" do
    port = QueuedInputPort.new
    port.read_available(Bytes.empty) { fail "Unexpected yield" }.should eq(0)
    expect_raises(ArgumentError, "Read-only buffer") do
      port.read_available("abc".to_slice) { fail "Unexpected yield" }
    end
    port.queue_queries.should eq(0)
    port.read_counts.should be_empty
  end

  it "preserves buffer validation when the port is closed" do
    port = TestPort.new
    port.read_available(Bytes.empty).should eq(0)
    port.read_available("".to_slice) { fail "Unexpected yield" }.should eq(0)
    expect_raises(ArgumentError, "Read-only buffer") { port.read_available("abc".to_slice) }
    expect_raises(SerialPort::ClosedError) { port.read_available(Bytes.new(4)) }
  end

  it "propagates callback failures without repeating the read" do
    port = QueuedInputPort.new
    expect_raises(Exception, "Callback failed") do
      port.read_available(Bytes.new(4)) { raise "Callback failed" }
    end
    port.queue_queries.should eq(1)
    port.read_counts.should eq([4])
  end

  it "requires an open port except for a zero limit" do
    port = TestPort.new
    port.read_available(max: 0).should be_empty
    expect_raises(ArgumentError, "Negative") { port.read_available(max: -1) }
    expect_raises(SerialPort::ClosedError) { port.read_available }
    expect_raises(SerialPort::ClosedError) { port.read_available(max: 1) }
  end
end
