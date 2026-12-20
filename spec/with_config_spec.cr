require "./support/config_trace"

private class SnapshotReadPort < TestPort
  getter snapshot : SerialPort::Port::Config?
  property result = SerialPort::ReturnCode::Ok
  property data_bits : Int32?
  getter fields_read = [] of Symbol

  protected def native_read_config(config : SerialPort::Port::Config) : SerialPort::ReturnCode
    @snapshot = config
    config.read_trace = fields_read
    if bits = data_bits
      SerialPort.check! LibSerialPort.set_config_data_bits(config, bits)
    end
    result
  end
end

describe SerialPort::Port, "#read_settings" do
  it "extracts each field once and releases the snapshot before returning" do
    port = SnapshotReadPort.new
    port.open
    port.data_bits = 8
    settings = port.read_settings
    port.fields_read.should eq(SerialPort::Port::Config::FIELDS.keys.to_a)
    expect_raises(SerialPort::ClosedError) { port.snapshot.should_not(be_nil).to_unsafe }
    port.close
    settings[:data_bits].should eq(8)
    settings[:parity].should be_nil
  end

  it "checks the connection and releases invalid or failed snapshots" do
    port = SnapshotReadPort.new
    expect_raises(SerialPort::ClosedError) { port.read_settings }
    port.snapshot.should be_nil
    port.open
    port.data_bits = 9
    expect_raises(SerialPort::UnsupportedOperationError) { port.read_settings }
    expect_raises(SerialPort::ClosedError) { port.snapshot.should_not(be_nil).to_unsafe }
    port.result = :err_supp
    expect_raises(SerialPort::NotSupportedError) { port.read_settings }
    expect_raises(SerialPort::ClosedError) { port.snapshot.should_not(be_nil).to_unsafe }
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

  it "rejects a snapshot containing settings outside the shard's supported range" do
    port = SnapshotReadPort.new
    port.open
    port.data_bits = 9
    expect_raises(SerialPort::UnsupportedOperationError, "Invalid data_bits: 9") { port.read_config }
    failed = port.snapshot.should_not(be_nil)
    expect_raises(SerialPort::ClosedError) { failed.to_unsafe }
  end

  it "accepts valid settings and preserves unspecified fields in a native snapshot" do
    port = SnapshotReadPort.new
    port.open
    port.data_bits = 8
    snapshot = port.read_config
    snapshot.data_bits.should eq(8)
    snapshot.parity.should be_nil
    snapshot.dup.same_settings?(snapshot).should be_true
  end
end

# Only the shared backend hooks are overridden; each public operation owns
# its configuration snapshots and performs the usual validation.
private class ConfigHookPort < TestPort
  getter current = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
  getter reads = 0
  getter writes = 0

  protected def native_read_config(config : SerialPort::Port::Config) : SerialPort::ReturnCode
    @reads += 1
    config.merge!(current)
    SerialPort::ReturnCode::Ok
  end

  protected def native_apply_config(config : SerialPort::Port::Config) : SerialPort::ReturnCode
    @writes += 1
    current.merge!(config)
    SerialPort::ReturnCode::Ok
  end
end

describe SerialPort::Port, "configuration hooks" do
  it "uses a shared backend for value snapshots, editable snapshots and scoped updates" do
    port = ConfigHookPort.new
    port.open
    snapshot = port.read_config
    port.read_settings.should eq(snapshot.to_named_tuple)
    port.reads.should eq(2)

    snapshot.baud_rate = 4800
    port.apply_config(snapshot)
    port.configure(baud_rate: 19200)
    port.configure(&.baud_rate=(38400))
    port.update_config(baud_rate: 57600)
    port.update_config(&.baud_rate=(115200))

    port.with_config(baud_rate: 9600) do
      port.read_settings[:baud_rate].should eq(9600)
    end
    port.current.matches?(baud_rate: 115200, parity: :odd).should be_true
    snapshot.baud_rate.should eq(4800)
    port.reads.should eq(6)
    port.writes.should eq(7)
  end
end

private class TemporaryConfigPort < TestPort
  getter current = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
  getter reads = 0
  getter snapshot_reads = [] of Symbol
  getter writes = 0
  getter applied_configs = [] of SerialPort::Port::Config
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

  protected def native_apply_config(config : SerialPort::Port::Config) : SerialPort::ReturnCode
    @writes += 1
    @applied_configs << config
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

private class AuditedConfigPort < TemporaryConfigPort
  getter history = [] of SerialPort::Port::Config

  def apply_config(config : SerialPort::Port::Config) : Nil
    @history << config
    super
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
      expect_raises(ArgumentError, "flow_control") { port.with_config(settings, flow_control: :none) { fail "yielded" } }
    {% end %}
    empty = SerialPort::Port::Config.new
    invalid = SerialPort::FlowControl.new(99)
    expect_raises(ArgumentError, "Invalid flow_control") { port.configure(empty, flow_control: invalid) }
    expect_raises(ArgumentError, "Invalid flow_control") { port.with_config(empty, flow_control: invalid) { fail "yielded" } }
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

describe SerialPort::Port, "#with_config" do
  it "does not pass short-lived internal settings to public apply_config overrides" do
    port = AuditedConfigPort.new
    port.open
    port.with_config(baud_rate: 4800) { port.current.baud_rate.should eq(4800) }
    port.current.baud_rate.should eq(9600)
    port.history.should be_empty

    settings = SerialPort::Port::Config.new(baud_rate: 19200)
    port.apply_config(settings)
    port.history.last.should be(settings)
  end

  it "releases the internal temporary copy without releasing the original snapshot" do
    port = TemporaryConfigPort.new
    port.open
    port.with_config(baud_rate: 4800) do
      temporary = port.applied_configs.first
      expect_raises(SerialPort::ClosedError) { temporary.to_unsafe }
    end
    # An overridden read_config may retain the original restoration snapshot.
    original = port.applied_configs.last
    original.baud_rate.should eq(9600)
  end

  it "releases the internal temporary copy even if it could only be partially applied" do
    port = TemporaryConfigPort.new
    port.open
    port.failures[1] = Exception.new("apply")
    expect_raises(Exception, "apply") { port.with_config(baud_rate: 4800) { fail "yielded" } }
    expect_raises(SerialPort::ClosedError) { port.applied_configs.first.to_unsafe }
    port.applied_configs.last.baud_rate.should eq(9600)
  end

  it "builds one temporary copy without reading overridden snapshot fields" do
    port = TemporaryConfigPort.new
    port.open
    port.current.data_bits = 8
    before = SerialPort::Port::Config.allocations
    port.with_config(baud_rate: 115200, parity: :none, data_bits: nil) do
      # One original snapshot and one temporary copy.
      SerialPort::Port::Config.allocations.should eq(before + 2)
      port.snapshot_reads.should eq([:data_bits, :stop_bits, :rts, :cts, :dtr, :dsr, :xon_xoff])
      port.current.matches?(baud_rate: 115200, parity: :none, data_bits: 8).should be_true
    end
    port.current.matches?(baud_rate: 9600, parity: :odd, data_bits: 8).should be_true
    port.writes.should eq(2)
  end

  it "rejects a finalized restoration snapshot even without temporary overrides" do
    port = FinalizedSnapshotPort.new
    port.open
    expect_raises(SerialPort::ClosedError, "Configuration has been finalized") do
      port.with_config { fail "yielded" }
    end
    port.writes.should eq(0)
  end

  it "requires a usable restoration snapshot even when overriding every field" do
    port = FinalizedSnapshotPort.new
    port.open
    expect_raises(SerialPort::ClosedError, "Configuration has been finalized") do
      port.with_config(baud_rate: 4800, data_bits: 8, parity: :none, stop_bits: 1,
        rts: :off, cts: :ignore, dtr: :off, dsr: :ignore, xon_xoff: :disabled) { fail "yielded" }
    end
    port.writes.should eq(0)
  end

  it "temporarily applies a reusable config and preset, then restores the original handshake" do
    port = TemporaryConfigPort.new
    port.open
    port.current.flow_control = :rts_cts
    original = port.current.to_named_tuple
    settings = SerialPort::Port::Config.new(baud_rate: 4800)
    before = settings.to_named_tuple
    result = port.with_config(settings, flow_control: :none) do |connection|
      connection.current.matches?(baud_rate: 4800, cts: :ignore).should be_true
      :done
    end
    result.should eq(:done)
    port.current.to_named_tuple.should eq(original)
    settings.to_named_tuple.should eq(before)
    port.reads.should eq(1)
    port.writes.should eq(2)
  end

  it "applies and restores the same settings through both overloads" do
    port = TemporaryConfigPort.new
    port.open
    original = port.current.to_named_tuple
    settings = SerialPort::Port::Config.new(baud_rate: 4800, parity: :none)
    applied = port.with_config(settings, &.current.to_named_tuple)
    port.current.to_named_tuple.should eq(original)
    port.with_config(**settings.to_named_tuple) do |connection|
      connection.current.to_named_tuple.should eq(applied)
    end
    port.current.to_named_tuple.should eq(original)
    port.reads.should eq(2)
    port.writes.should eq(4)
  end

  it "overlays a reusable partial config without modifying it" do
    port = TemporaryConfigPort.new
    port.open
    settings = SerialPort::Port::Config.new(baud_rate: 4800)
    before = settings.to_named_tuple
    result = port.with_config(settings) do |connection|
      connection.should be(port)
      connection.current.matches?(baud_rate: 4800, parity: :odd).should be_true
      :done
    end
    result.should eq(:done)
    settings.to_named_tuple.should eq(before)
    port.current.matches?(baud_rate: 9600, parity: :odd).should be_true
    port.reads.should eq(1)
    port.writes.should eq(2)
  end

  it "skips the initial write for an empty config and restores on early exit" do
    port = TemporaryConfigPort.new
    port.open
    port.with_config(SerialPort::Port::Config.new) do |connection|
      connection.writes.should eq(0)
      connection.update_config(baud_rate: 4800)
      break
    end
    port.current.baud_rate.should eq(9600)
    port.writes.should eq(2)
  end

  it "rejects invalid native settings before reading the device" do
    port = TemporaryConfigPort.new
    port.open
    settings = SerialPort::Port::Config.new
    settings.parity_override = SerialPort::Parity.new(99)
    expect_raises(ArgumentError, "Invalid parity") { port.with_config(settings) { fail "yielded" } }
    port.reads.should eq(0)
    port.writes.should eq(0)
  end

  it "checks connection state and config lifetime before reading a snapshot" do
    port = TemporaryConfigPort.new
    settings = SerialPort::Port::Config.new
    settings.finalize
    expect_raises(SerialPort::ClosedError, "Port is closed") { port.with_config(settings) { fail "yielded" } }
    port.open
    expect_raises(SerialPort::ClosedError, "Configuration has been finalized") { port.with_config(settings) { fail "yielded" } }
    port.reads.should eq(0)
    port.configure do
      expect_raises(SerialPort::ConfigurationConflictError) { port.with_config(settings) { fail "yielded" } }
    end
    port.reads.should eq(1)
  end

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
    {% for field, value in {rts: :off, cts: :ignore, dtr: :on, dsr: :ignore, xon_xoff: :disabled} %}
      expect_raises(ArgumentError, "flow_control") do
        port.with_config(flow_control: :none, {{ field.id }}: {{ value }}) { fail "yielded" }
      end
    {% end %}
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

  it "does not yield or write if the connection changes during snapshot acquisition" do
    [false, true].each do |reopen|
      port = TemporaryConfigPort.new
      port.open
      port.after_read = ->(target : TemporaryConfigPort) { target.change_connection(reopen: reopen) }
      expect_raises(SerialPort::ClosedError, "Port connection changed") do
        port.with_config { fail "yielded" }
      end
      port.writes.should eq(0)
      port.open?.should eq(reopen)
    end
  end

  it "does not read or copy a stale snapshot when temporary overrides are supplied" do
    [false, true].each do |reopen|
      port = TemporaryConfigPort.new
      port.open
      port.after_read = ->(target : TemporaryConfigPort) { target.change_connection(reopen: reopen) }
      before = SerialPort::Port::Config.allocations
      expect_raises(SerialPort::ClosedError, "Port connection changed") do
        port.with_config(baud_rate: 4800) { fail "yielded" }
      end
      SerialPort::Port::Config.allocations.should eq(before + 1)
      port.snapshot_reads.should be_empty
      port.writes.should eq(0)
      port.open?.should eq(reopen)
      port.close
    end
  end

  it "does not yield or restore if the connection changes during the initial write" do
    [false, true].each do |reopen|
      port = TemporaryConfigPort.new
      port.open
      port.after_write = ->(target : TemporaryConfigPort) { target.change_connection(reopen: reopen) }
      expect_raises(SerialPort::ClosedError, "Port connection changed") do
        port.with_config(baud_rate: 4800) { fail "yielded" }
      end
      port.writes.should eq(1)
      port.open?.should eq(reopen)
    end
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

describe SerialPort::Port, "#update_config" do
  it "releases internal settings on success and application failure" do
    port = TemporaryConfigPort.new
    port.open
    port.update_config(baud_rate: 4800)
    expect_raises(SerialPort::ClosedError) { port.applied_configs.last.to_unsafe }
    port.failures[2] = Exception.new("apply")
    expect_raises(Exception, "apply") { port.update_config(baud_rate: 19200) }
    expect_raises(SerialPort::ClosedError) { port.applied_configs.last.to_unsafe }
  end

  it "keeps configurations supplied or received by application code usable" do
    port = TemporaryConfigPort.new
    port.open
    user_config = SerialPort::Port::Config.new(baud_rate: 4800)
    port.apply_config(user_config)
    port.applied_configs.last.should be(user_config)
    user_config.baud_rate.should eq(4800)
    updated = nil
    port.update_config(baud_rate: 19200) { |settings| updated = settings }
    port.applied_configs.last.should be(updated)
    updated.should_not(be_nil).baud_rate.should eq(19200)
    configured = nil
    port.configure(baud_rate: 9600) { |settings| configured = settings }
    port.applied_configs.last.should be(configured)
    configured.should_not(be_nil).baud_rate.should eq(9600)
  end
end
