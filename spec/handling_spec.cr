require "./spec_helper"

# Simulate a device that disconnects before the block closes its handle.
private class DisconnectedPort < SerialPort::Port
  getter? close_attempted = false

  def initialize(name : String)
    @ptr = Pointer(LibSerialPort::Port).null
  end

  def open(mode : LibSerialPort::Mode) : Bool
    @opened = true
  end

  def close : Bool
    @close_attempted = true
    raise SerialPort::OSError.new("Disconnected", 5)
  end

  def finalize
  end
end

describe SerialPort::Port do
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
    opened.not_nil!.close_attempted?.should be_true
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
