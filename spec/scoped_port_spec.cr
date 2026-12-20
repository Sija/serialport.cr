require "./spec_helper"

private class ScopedTestPort < TestPort
  getter opens = 0
  getter closes = 0

  def initialize(name : String = "test")
    super()
  end

  private def native_open(mode)
    @opens += 1
    super
  end

  private def native_close
    @closes += 1
    super
  end
end

describe SerialPort::Port do
  it "returns the result of a scoped instance open and releases its connection" do
    port = ScopedTestPort.new
    port.open(:read) do |opened|
      opened.should be(port)
      opened.open?.should be_true
      42
    end.should eq(42)
    port.closed?.should be_true
    port.closes.should eq(1)
  end

  it "rejects a scoped open on an already-open port before yielding" do
    port = ScopedTestPort.new
    port.open
    expect_raises(SerialPort::InvalidStateError, "Port is already open") { port.open { fail "Unexpected yield" } }
    port.open?.should be_true
    port.opens.should eq(1)
    port.closes.should eq(0)
    port.close
  end

  it "releases its connection even on a non-local break" do
    port = ScopedTestPort.new
    result = port.open { break 42 }
    result.should eq(42)
    port.closed?.should be_true
    port.closes.should eq(1)
  end

  it "does not close a replacement connection opened in a scoped block" do
    port = ScopedTestPort.new
    port.open do
      port.close
      port.open
    end
    port.open?.should be_true
    port.closes.should eq(1)
    port.close
  end

  it "does not close a replacement connection from a class-level scoped block" do
    port = ScopedTestPort.open("test") do |opened|
      opened.close
      opened.open
      opened
    end
    port.open?.should be_true
    port.closes.should eq(1)
    port.close
  end

  it "keeps the original exception when instance opening cleanup fails" do
    port = DisconnectedPort.new("test")
    original = Exception.new("primary")
    failure = expect_raises(Exception) do
      port.open { raise original }
    end
    failure.should be(original)
    port.close_attempts.should eq(1)
  end
end

private class ScopedBreakPort < TestPort
  getter starts = 0
  getter ends = 0
  property? fail_to_end = false
  property? fail_to_start = false
  property? replace_on_start = false
  property? replace_on_end = false
  property start_result : SerialPort::ReturnCode = :ok

  private def native_start_break
    @starts += 1
    raise SerialPort::OSError.new("Unable to start break", 5) if fail_to_start?
    if replace_on_start?
      close
      open
    end
    start_result
  end

  private def native_end_break
    @ends += 1
    raise SerialPort::OSError.new("Unable to end break", 5) if fail_to_end?
    if replace_on_end?
      close
      open
      start_break
    end
    SerialPort::ReturnCode::Ok
  end
end

describe SerialPort::Port do
  it "treats breaks as device controls and forwards repeated manual requests" do
    port = ScopedBreakPort.new
    port.open(:read) do
      2.times { port.start_break }
      port.break_active?.should be_true
      2.times { port.end_break }
      port.break_active?.should be_false
      port.with_break { port.break_active?.should be_true }
      port.send_break(1.nanosecond)
      port.starts.should eq(4)
      port.ends.should eq(4)
      port.break_active?.should be_false
    end
  end

  it "inspects the local mode and break ownership only while open" do
    port = ScopedBreakPort.new
    port.open(:write)
    port.with_break do
      port.inspect.should end_with(" state=Open mode=Write break=Scoped>")
    end
    port.inspect.should end_with(" state=Open mode=Write>")
    port.start_break
    port.inspect.should end_with(" state=Open mode=Write break=Manual>")
    port.close
    port.inspect.should end_with(" state=Closed>")
  end

  it "reports the tracked break state only for the current open connection" do
    port = ScopedBreakPort.new
    port.break_active?.should be_false
    port.open
    port.break_active?.should be_false
    port.start_break
    port.break_active?.should be_true
    port.end_break
    port.break_active?.should be_false
    port.start_break
    port.close
    port.break_active?.should be_false
    port.open
    port.break_active?.should be_false
    port.start_break
    port.finalize
    port.break_active?.should be_false
  end

  it "releases the break when a scoped block completes or exits early" do
    port = ScopedBreakPort.new
    port.open
    port.with_break do |connection|
      connection.should be(port)
      connection.break_active?.should be_true
      42
    end.should eq(42)
    port.break_active?.should be_false
    result = port.with_break { break "done" }
    port.break_active?.should be_false
    result.should eq("done")
    port.starts.should eq(2)
    port.ends.should eq(2)
    port.close
  end

  it "does not allow a scoped break to take over an active manual break" do
    port = ScopedBreakPort.new
    port.open
    port.start_break
    expect_raises(SerialPort::InvalidStateError) { port.with_break { fail "Unexpected yield" } }
    port.starts.should eq(1)
    port.ends.should eq(0)
    port.end_break
    port.close
  end

  it "guards an active scoped break against nested or manual modification" do
    port = ScopedBreakPort.new
    port.open
    port.with_break do
      expect_raises(SerialPort::InvalidStateError) { port.with_break { fail "Unexpected yield" } }
      expect_raises(SerialPort::InvalidStateError) { port.start_break }
      expect_raises(SerialPort::InvalidStateError) { port.end_break }
    end
    port.starts.should eq(1)
    port.ends.should eq(1)
    port.close
  end

  it "does not yield or clean up a replacement connection when starting a scoped break" do
    port = ScopedBreakPort.new
    port.open
    port.replace_on_start = true
    expect_raises(SerialPort::ClosedError, "Port connection changed") do
      port.with_break { fail "yielded a replacement" }
    end
    port.break_active?.should be_false
    port.ends.should eq(0)
    port.close
  end

  it "does not mark a replacement connection as holding a manual break" do
    port = ScopedBreakPort.new
    port.open
    port.replace_on_start = true
    expect_raises(SerialPort::ClosedError, "Port connection changed") { port.start_break }
    port.break_active?.should be_false
    port.ends.should eq(0)
    port.close
  end

  it "does not clear a replacement connection's own break during release" do
    [false, true].each do |scoped|
      port = ScopedBreakPort.new
      port.open
      port.replace_on_end = true
      expect_raises(SerialPort::ClosedError, "Port connection changed") do
        if scoped
          port.with_break { }
        else
          port.start_break
          port.end_break
        end
      end
      port.break_active?.should be_true
      port.ends.should eq(1)
      port.close
    end
  end

  it "does not release a break on a replacement connection" do
    port = ScopedBreakPort.new
    port.open
    port.with_break do
      port.close
      port.break_active?.should be_false
      port.open
      port.break_active?.should be_false
      port.start_break
    end
    port.break_active?.should be_true
    port.starts.should eq(2)
    port.ends.should eq(0)
    port.end_break
    port.close
  end

  it "does not carry a manual break into a newly opened connection" do
    port = ScopedBreakPort.new
    port.open
    port.start_break
    port.close
    port.open
    port.with_break { nil }
    port.starts.should eq(2)
    port.ends.should eq(1)
    port.close
  end

  it "permits a scoped break after reopening within a previous scope" do
    port = ScopedBreakPort.new
    port.open
    port.with_break do
      port.close
      port.open
      port.with_break { nil }
    end
    port.starts.should eq(2)
    port.ends.should eq(1)
    port.close
  end

  it "preserves the original error when break cleanup fails" do
    port = ScopedBreakPort.new
    port.open
    port.fail_to_end = true
    original = Exception.new("primary")
    failure = expect_raises(Exception) { port.with_break { raise original } }
    failure.should be(original)
    port.ends.should eq(1)
    port.break_active?.should be_true
    port.fail_to_end = false
    port.end_break
    port.break_active?.should be_false
    port.close
  end

  it "propagates a break cleanup failure after successful completion" do
    port = ScopedBreakPort.new
    port.open
    port.fail_to_end = true
    expect_raises(SerialPort::OSError, "Unable to end break") { port.with_break { 42 } }
    port.ends.should eq(1)
    expect_raises(SerialPort::InvalidStateError) { port.with_break { fail "Unexpected yield" } }
    port.break_active?.should be_true
    port.fail_to_end = false
    port.end_break
    port.break_active?.should be_false
    port.with_break { nil }
    port.ends.should eq(3)
    port.close
  end

  it "does not yield or attempt cleanup if asserting a break fails" do
    port = ScopedBreakPort.new
    port.open
    port.fail_to_start = true
    expect_raises(SerialPort::OSError, "Unable to start break") do
      port.with_break { fail "Unexpected yield" }
    end
    port.starts.should eq(1)
    port.ends.should eq(0)
    port.break_active?.should be_false
    port.fail_to_start = false
    port.with_break { nil }
    port.ends.should eq(1)
    port.close
  end

  it "does not acquire manual or scoped break ownership when native assertion returns an error" do
    port = ScopedBreakPort.new
    port.open
    port.start_result = :err_arg
    expect_raises(SerialPort::InvalidArgumentError) { port.start_break }
    port.break_active?.should be_false
    expect_raises(SerialPort::InvalidArgumentError) do
      port.with_break { fail "Unexpected yield" }
    end
    port.break_active?.should be_false
    port.starts.should eq(2)
    port.ends.should eq(0)
    port.start_result = :ok
    port.with_break { port.break_active?.should be_true }
    port.break_active?.should be_false
    port.starts.should eq(3)
    port.ends.should eq(1)
    port.close
  end

  it "checks the break duration before asserting the break" do
    port = ScopedBreakPort.new
    port.open
    expect_raises(ArgumentError) { port.send_break(-1.nanosecond) }
    expect_raises(ArgumentError) { port.send_break(Time::Span::ZERO) }
    port.starts.should eq(0)
    port.send_break(1.nanosecond)
    port.starts.should eq(1)
    port.ends.should eq(1)
    port.close
  end
end
