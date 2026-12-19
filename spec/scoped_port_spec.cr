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
    expect_raises(SerialPort::Error) { port.open { fail "Unexpected yield" } }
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
