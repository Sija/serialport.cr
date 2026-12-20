require "./support/config_trace"

private class SnapshotReadPort < TestPort
  getter snapshot : SerialPort::Port::Config?
  property result = SerialPort::ReturnCode::Ok

  private def native_read_config(config : SerialPort::Port::Config)
    @snapshot = config
    result
  end
end

describe SerialPort::Port, "#read_config" do
  it "releases a failed snapshot before propagating the native error" do
    port = SnapshotReadPort.new
    port.open
    port.result = SerialPort::ReturnCode::ErrSupp
    expect_raises(SerialPort::NotSupportedError) { port.read_config }
    failed = port.snapshot.should_not(be_nil)
    expect_raises(SerialPort::ClosedError) { failed.to_unsafe }

    port.result = SerialPort::ReturnCode::Ok
    snapshot = port.read_config
    snapshot.should be(port.snapshot)
    snapshot.to_unsafe.null?.should be_false
    port.close
  end
end

private class TemporaryConfigPort < TestPort
  getter current = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
  getter reads = 0
  getter snapshot_reads = [] of Symbol
  getter writes = 0
  property after_read : Proc(TemporaryConfigPort, Nil)?
  property after_write : Proc(TemporaryConfigPort, Nil)?
  getter failures = {} of Int32 => Exception

  def change_connection(*, reopen : Bool) : Nil
    close
    open if reopen
  end

  def read_config : SerialPort::Port::Config
    @reads += 1
    snapshot = current.dup
    snapshot.read_trace = snapshot_reads
    after_read.try(&.call(self))
    snapshot
  end

  private def native_apply_config(config : SerialPort::Port::Config)
    @writes += 1
    # A device may accept part of the configuration before reporting failure.
    current.baud_rate = config.baud_rate if config.baud_rate
    if error = failures[writes]?
      raise error
    end
    current.merge!(config)
    after_write.try(&.call(self))
    SerialPort::ReturnCode::Ok
  end
end

private class FinalizedSnapshotPort < TemporaryConfigPort
  def read_config : SerialPort::Port::Config
    super.tap(&.finalize)
  end
end

describe SerialPort::Port, "#configure" do
  it "overlays a reusable config just like keyword settings without modifying it" do
    port = TemporaryConfigPort.new
    port.open
    settings = SerialPort::Port::Config.new(baud_rate: 4800, data_bits: 8)
    before = settings.to_named_tuple
    port.configure(settings).should be_nil
    port.reads.should eq(1)
    port.writes.should eq(1)
    port.current.matches?(baud_rate: 4800, data_bits: 8, parity: :odd).should be_true
    port.current.baud_rate = 9600
    port.configure(**before)
    port.current.matches?(baud_rate: 4800, data_bits: 8, parity: :odd).should be_true

    port.current.baud_rate = 9600
    port.configure(settings) do |snapshot|
      snapshot.matches?(baud_rate: 4800, data_bits: 8, parity: :odd).should be_true
      snapshot.baud_rate = 19200
      snapshot.stop_bits = 2
      :ignored
    end.should be_nil
    port.reads.should eq(3)
    port.writes.should eq(3)
    port.current.matches?(baud_rate: 19200, stop_bits: 2, parity: :odd).should be_true
    settings.to_named_tuple.should eq(before)
  end

  it "applies a preset to the device snapshot without changing the reusable config" do
    port = TemporaryConfigPort.new
    port.open
    port.current.flow_control = :rts_cts
    settings = SerialPort::Port::Config.new(baud_rate: 4800)
    before = settings.to_named_tuple

    port.configure(settings, flow_control: :none)
    port.current.matches?(baud_rate: 4800, cts: :ignore).should be_true
    port.configure(settings, flow_control: :rts_cts) do |snapshot|
      snapshot.matches?(baud_rate: 4800, cts: :flow_control).should be_true
      snapshot.stop_bits = 2
    end
    port.current.matches?(stop_bits: 2, cts: :flow_control).should be_true
    settings.to_named_tuple.should eq(before)
    port.reads.should eq(2)
    port.writes.should eq(2)
  end

  it "treats a preset alone as an update even with an empty reusable config" do
    port = TemporaryConfigPort.new
    port.open
    empty = SerialPort::Port::Config.new
    port.configure(empty, flow_control: nil)
    port.reads.should eq(0)
    port.configure(empty, flow_control: :rts_cts)
    port.current.cts.should eq(SerialPort::CTS::FlowControl)
    empty.empty?.should be_true
    port.reads.should eq(1)
    port.writes.should eq(1)
  end

  it "rejects conflicting or invalid reusable presets before reading, writing or yielding" do
    port = TemporaryConfigPort.new
    port.open
    {% for field, value in {rts: :off, cts: :ignore, dtr: :on, dsr: :ignore, xon_xoff: :disabled} %}
      settings = SerialPort::Port::Config.new({{ field.id }}: {{ value }})
      expect_raises(ArgumentError, "flow_control") { port.configure(settings, flow_control: :none) }
      expect_raises(ArgumentError, "flow_control") { port.configure(settings, flow_control: :none) { fail "yielded" } }
    {% end %}
    empty = SerialPort::Port::Config.new
    invalid = SerialPort::FlowControl.new(99)
    expect_raises(ArgumentError, "Invalid flow_control") { port.configure(empty, flow_control: invalid) }
    port.reads.should eq(0)
    port.writes.should eq(0)
  end

  it "skips empty config overlays only without a block and honors cancellation" do
    port = TemporaryConfigPort.new
    port.open
    empty = SerialPort::Port::Config.new
    port.configure(empty)
    port.reads.should eq(0)
    port.writes.should eq(0)
    port.configure(empty, &.data_bits=(7))
    port.current.data_bits.should eq(7)
    port.configure(SerialPort::Port::Config.new(baud_rate: 4800)) { break }
    port.current.baud_rate.should eq(9600)
    port.reads.should eq(2)
    port.writes.should eq(1)
  end

  it "checks connection state and edit conflicts before validating a reusable config" do
    port = TemporaryConfigPort.new
    settings = SerialPort::Port::Config.new
    settings.parity_override = SerialPort::Parity.new(99)
    expect_raises(SerialPort::ClosedError) { port.configure(settings) }
    port.open
    expect_raises(ArgumentError, "Invalid parity") { port.configure(settings) }
    expect_raises(ArgumentError, "Invalid parity") { port.configure(settings) { fail "yielded" } }
    port.reads.should eq(0)
    port.writes.should eq(0)
    settings.finalize
    port.configure do
      expect_raises(SerialPort::ConfigurationConflictError) { port.configure(settings) }
      expect_raises(SerialPort::ConfigurationConflictError) { port.configure(settings) { fail "yielded" } }
    end
    expect_raises(SerialPort::ClosedError) { port.configure(settings) }
    port.reads.should eq(1)
  end

  it "does not yield a snapshot from a closed or replaced connection" do
    [false, true].each do |reopen|
      port = TemporaryConfigPort.new
      port.open
      port.after_read = ->(target : TemporaryConfigPort) { target.change_connection(reopen: reopen) }
      expect_raises(SerialPort::ClosedError, "Port connection changed while editing configuration") do
        port.configure(baud_rate: 4800) { fail "yielded a stale snapshot" }
      end
      port.writes.should eq(0)
      port.open?.should eq(reopen)
      port.after_read = nil
      port.open unless reopen
      port.configure(baud_rate: 19200)
      port.writes.should eq(1)
    end
  end
end
