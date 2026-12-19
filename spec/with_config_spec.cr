require "./spec_helper"

private class TemporaryConfigPort < TestPort
  getter current = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
  getter reads = 0
  getter writes = 0
  getter failures = {} of Int32 => Exception

  def read_config : SerialPort::Port::Config
    @reads += 1
    current.dup
  end

  private def native_apply_config(config : SerialPort::Port::Config)
    @writes += 1
    # A device may accept part of the configuration before reporting failure.
    current.baud_rate = config.baud_rate if config.baud_rate
    if error = failures[writes]?
      raise error
    end
    current.merge!(config)
    SerialPort::ReturnCode::Ok
  end
end

describe SerialPort::Port, "#with_config" do
  it "returns the block result and restores nested snapshots in reverse order" do
    port = TemporaryConfigPort.new
    port.open
    result = port.with_config(baud_rate: 115200, parity: :none) do |outer|
      outer.should be(port)
      outer.current.matches?(baud_rate: 115200, parity: :none).should be_true
      outer.with_config(baud_rate: 19200) do |inner|
        inner.current.matches?(baud_rate: 19200, parity: :none).should be_true
      end
      outer.current.matches?(baud_rate: 115200, parity: :none).should be_true
      :done
    end
    result.should eq(:done)
    port.current.matches?(baud_rate: 9600, parity: :odd).should be_true
    port.reads.should eq(2)
    port.writes.should eq(4)
  end

  it "supports flow-control presets and restores after an early exit" do
    port = TemporaryConfigPort.new
    port.open
    port.current.flow_control = :rts_cts
    original = port.current.to_named_tuple
    result = port.with_config(flow_control: :none) do
      port.current.cts.should eq(SerialPort::CTS::Ignore)
      break 42
    end
    result.should eq(42)
    port.current.to_named_tuple.should eq(original)
  end

  it "restores known settings without guessing values the device did not report" do
    port = TemporaryConfigPort.new
    port.open
    port.current.parity = nil
    port.with_config(baud_rate: 4800, parity: :even) do
      port.current.matches?(baud_rate: 4800, parity: :even).should be_true
    end
    port.current.matches?(baud_rate: 9600, parity: :even).should be_true
  end

  it "reapplies a nonempty snapshot even when the block makes no changes" do
    port = TemporaryConfigPort.new
    port.open
    port.with_config { port.writes.should eq(0) }
    port.reads.should eq(1)
    port.writes.should eq(1)
  end

  it "preserves changes only for the scope even without initial overrides" do
    port = TemporaryConfigPort.new
    port.open
    port.with_config do
      port.writes.should eq(0)
      port.update_config(baud_rate: 4800)
    end
    port.current.baud_rate.should eq(9600)
  end

  it "validates state, conflicts and keywords before reading or yielding" do
    port = TemporaryConfigPort.new
    expect_raises(SerialPort::ClosedError) { port.with_config(baud_rate: -1) { fail "yielded" } }
    port.open
    expect_raises(ArgumentError) { port.with_config(parity: :invalid) { fail "yielded" } }
    expect_raises(ArgumentError) { port.with_config(flow_control: :none, rts: :off) { fail "yielded" } }
    port.reads.should eq(0)
    port.configure do
      expect_raises(SerialPort::ConfigurationConflictError) { port.with_config { fail "yielded" } }
    end
    port.reads.should eq(1)
  end

  it "restores after a partial initial failure without yielding" do
    port = TemporaryConfigPort.new
    port.open
    original = Exception.new("apply")
    port.failures[1] = original
    expect_raises(Exception) { port.with_config(baud_rate: 4800) { fail "yielded" } }.should be(original)
    port.writes.should eq(2)
    port.current.baud_rate.should eq(9600)
  end

  it "restores on block errors and keeps the primary exception if cleanup fails" do
    port = TemporaryConfigPort.new
    port.open
    original = Exception.new("operation")
    expect_raises(Exception) { port.with_config(baud_rate: 4800) { raise original } }.should be(original)
    port.current.baud_rate.should eq(9600)
    port.failures[4] = Exception.new("restore")
    expect_raises(Exception) { port.with_config(baud_rate: 4800) { raise original } }.should be(original)
    port.writes.should eq(4)
  end

  it "propagates restoration errors after a successful operation" do
    port = TemporaryConfigPort.new
    port.open
    port.failures[2] = Exception.new("restore")
    expect_raises(Exception, "restore") { port.with_config(baud_rate: 4800) { :done } }
  end

  it "never writes to a closed or replacement connection on exit" do
    [false, true].each do |reopen|
      port = TemporaryConfigPort.new
      port.open
      port.with_config(baud_rate: 4800) do |connection|
        connection.close
        connection.open if reopen
      end
      port.writes.should eq(1)
      port.open?.should eq(reopen)
    end
  end
end
