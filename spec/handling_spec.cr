require "./spec_helper"

describe SerialPort::Port do
  it "retires a failed handle without retrying close or permitting stale I/O" do
    port = DisconnectedPort.new("test")
    port.open(:read_write)
    expect_raises(SerialPort::OSError) { port.close }
    port.opened?.should be_false
    port.retired?.should be_true
    port.close.should be_false
    expect_raises(SerialPort::ClosedError) { port.open(:read_write) }
    expect_raises(SerialPort::ClosedError) { port.nonblocking_read(1) }
    expect_raises(SerialPort::ClosedError) { port.blocking_write("hello") }
    expect_raises(SerialPort::ClosedError) { port.to_unsafe }
    expect_raises(SerialPort::ClosedError) { port.handle }
    expect_raises(SerialPort::ClosedError) { port.wait(:rxready, 1.millisecond) }
    port.finalize
    port.close_attempts.should eq(1)
  end

  it "distinguishes reusable closed ports from permanently retired ones" do
    port = TestPort.new
    port.retired?.should be_false
    port.open(:read_write)
    port.close
    port.retired?.should be_false
    port.finalize
    port.retired?.should be_true
    port.closed?.should be_true
  end

  it "rejects allocating reads on closed and retired ports before allocation" do
    port = TestPort.new
    {% for method in %w[blocking_read blocking_read_next nonblocking_read] %}
      expect_raises(SerialPort::ArgumentError) { port.{{ method.id }}(1) }
    {% end %}
    port.finalize
    {% for method in %w[blocking_read blocking_read_next nonblocking_read] %}
      expect_raises(SerialPort::ClosedError) { port.{{ method.id }}(1) }
      port.{{ method.id }}(0).should be_empty
    {% end %}
  end

  it "reports a close failure after a successful operation" do
    expect_raises(SerialPort::OSError, "Disconnected") do
      DisconnectedPort.open("test") { 42 }
    end
  end

  it "preserves the original failure when cleanup also fails" do
    original = Exception.new("Read failed")
    opened = nil
    failure = expect_raises(Exception) do
      DisconnectedPort.open("test") do |port|
        opened = port
        raise original
      end
    end
    failure.should be(original)
    opened.should_not(be_nil).close_attempts.should eq(1)
  end
end

private class BrokenBackend < Log::Backend
  def initialize
    super(:sync)
  end

  def write(entry : Log::Entry)
    raise "logging failed"
  end
end

describe SerialPort do
  it "logs the secondary close failure without replacing the original exception" do
    log = SerialPort::Log
    backend, level = log.backend, log.level
    output = IO::Memory.new
    begin
      log.backend = Log::IOBackend.new(output, dispatcher: :sync)
      log.level = :warn
      expect_raises(Exception, "read failed") do
        DisconnectedPort.open("test") { raise "read failed" }
      end
      output.to_s.should contain("Failed to close test")
      output.to_s.should contain("Disconnected")
    ensure
      log.backend = backend
      log.level = level
    end
  end

  it "keeps native outcomes and the original operation error when logging fails" do
    log = SerialPort::Log
    backend, level = log.backend, log.level
    begin
      log.backend = BrokenBackend.new
      log.level = :debug
      SerialPort.check!(LibSerialPort::Return::OK)
      expect_raises(SerialPort::ArgumentError) { SerialPort.check_count!(-1) }
      original = Exception.new("read failed")
      failure = expect_raises(Exception) do
        DisconnectedPort.open("test") { raise original }
      end
      failure.should be(original)
    ensure
      log.backend = backend
      log.level = level
    end
  end
end
