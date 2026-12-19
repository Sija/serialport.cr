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
end

describe SerialPort::Port, "#read_available" do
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

  it "requires an open port except for a zero limit" do
    port = TestPort.new
    port.read_available(max: 0).should be_empty
    expect_raises(ArgumentError, "Negative") { port.read_available(max: -1) }
    expect_raises(SerialPort::ClosedError) { port.read_available }
    expect_raises(SerialPort::ClosedError) { port.read_available(max: 1) }
  end
end
