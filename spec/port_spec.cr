require "./spec_helper"

describe SerialPort::Timeout do
  it "accepts the published timeout limits but not one nanosecond more" do
    transfer = SerialPort::MAX_TRANSFER_TIMEOUT
    readiness = SerialPort::MAX_READINESS_TIMEOUT
    transfer.should eq(UInt32::MAX.milliseconds)
    {% if flag?(:win32) %}
      readiness.should eq(transfer - 1.millisecond)
    {% else %}
      readiness.should eq(transfer)
    {% end %}
    SerialPort::Timeout.transfer_ms(transfer).should eq(UInt32::MAX)
    SerialPort::Timeout.readiness_ms(readiness).milliseconds.should eq(readiness)
    expect_raises(ArgumentError) { SerialPort::Timeout.transfer_ms(transfer + 1.nanosecond) }
    expect_raises(ArgumentError) { SerialPort::Timeout.readiness_ms(readiness + 1.nanosecond) }
  end

  it "validates timeouts before skipping empty transfers on a closed port" do
    port = TestPort.new
    expect_raises(ArgumentError) { port.wait(:rx_ready, Time::Span::ZERO) }
    {Time::Span::ZERO, -1.nanosecond, UInt32::MAX.milliseconds + 1.nanosecond}.each do |timeout|
      {% for method in %w[read_up_to read_some read_fully] %}
        expect_raises(ArgumentError) { port.{{ method.id }}(0, timeout) }
        expect_raises(ArgumentError) { port.{{ method.id }}(Bytes.empty, timeout) }
      {% end %}
      {% for method in %w[write_up_to write_fully] %}
        expect_raises(ArgumentError) { port.{{ method.id }}("", timeout) }
        expect_raises(ArgumentError) { port.{{ method.id }}(Bytes.empty, timeout) }
      {% end %}
    end
  end

  it "rejects waits that round up to the Windows infinite sentinel" do
    max = UInt32::MAX.milliseconds
    SerialPort::Timeout.readiness_ms(nil).should eq(0_u32)
    SerialPort::Timeout.readiness_ms(max - 1.millisecond).should eq(UInt32::MAX - 1)
    {% if flag?(:win32) %}
      expect_raises(ArgumentError) { SerialPort::Timeout.readiness_ms(max - 1.nanosecond) }
      expect_raises(ArgumentError) { SerialPort::Timeout.readiness_ms(max) }
    {% else %}
      SerialPort::Timeout.readiness_ms(max).should eq(UInt32::MAX)
    {% end %}
    SerialPort::Timeout.transfer_ms(max).should eq(UInt32::MAX)
  end

  it "applies the Windows read-next limit after rounding for both overloads" do
    port = TestPort.new
    max = UInt32::MAX.milliseconds
    port.read_some(0, max - 1.millisecond).should be_empty
    port.read_some(Bytes.empty, nil).should eq(0)
    [max - 1.nanosecond, max].each do |timeout|
      {% if flag?(:win32) %}
        expect_raises(ArgumentError) { port.read_some(0, timeout) }
        expect_raises(ArgumentError) { port.read_some(Bytes.empty, timeout) }
      {% else %}
        port.read_some(0, timeout).should be_empty
        port.read_some(Bytes.empty, timeout).should eq(0)
      {% end %}
      port.read_up_to(0, timeout).should be_empty
      port.write_up_to("", timeout).should eq(0)
    end
  end

  it "reserves nil for infinite waits and rounds fractional milliseconds up" do
    SerialPort::Timeout.transfer_ms(nil).should eq(0_u32)
    SerialPort::Timeout.transfer_ms(1.nanosecond).should eq(1_u32)
    SerialPort::Timeout.transfer_ms(1.second + 1.nanosecond).should eq(1001_u32)
    SerialPort::Timeout.transfer_ms(UInt32::MAX.milliseconds).should eq(UInt32::MAX)
    expect_raises(ArgumentError) { SerialPort::Timeout.transfer_ms(-1.nanosecond) }
    expect_raises(ArgumentError) { SerialPort::Timeout.transfer_ms(UInt32::MAX.milliseconds + 1.nanosecond) }
  end

  it "rounds exactly at nanosecond boundaries throughout the native range" do
    {1_u32, 999_u32, 1000_u32, 1001_u32, UInt32::MAX - 1, UInt32::MAX}.each do |millis|
      exact = millis.milliseconds
      SerialPort::Timeout.transfer_ms(exact - 1.nanosecond).should eq(millis)
      SerialPort::Timeout.transfer_ms(exact).should eq(millis)
      if millis < UInt32::MAX
        SerialPort::Timeout.transfer_ms(exact + 1.nanosecond).should eq(millis + 1)
      end
    end
  end

  it "rejects extreme spans without overflowing native milliseconds" do
    expect_raises(ArgumentError, "Timeout exceeds UInt32 milliseconds") do
      SerialPort::Timeout.transfer_ms(Time::Span::MAX)
    end
    expect_raises(ArgumentError, "Negative timeout") do
      SerialPort::Timeout.transfer_ms(Time::Span::MIN)
    end
  end
end

private class IdentifiedPort < SerialPort::Port
  getter id : Int32

  def initialize(@id : Int32, name : String)
    super(name)
  end
end

describe SerialPort::Port, "#dup" do
  it "supports base-typed collections even when subclasses require extra arguments" do
    ports = [TestPort.new] of SerialPort::Port
    ports.first.finalize
    expect_raises(SerialPort::ClosedError) { ports.map(&.dup) }
  end
end

{% if flag?(:darwin) %}
  @[Link("util")]
  lib LibPTY
    fun openpty(master : Int32*, slave : Int32*, name : UInt8*, termios : Void*, winsize : Void*) : Int32
  end

  private def with_pty(&)
    name = Bytes.new(1024)
    raise "openpty failed" unless LibPTY.openpty(out master, out slave, name, nil, nil) == 0
    begin
      yield String.new(name.to_unsafe)
    ensure
      LibC.close(master)
      LibC.close(slave)
    end
  end

  describe SerialPort::Port do
    it "retires a finalized descriptor exactly once" do
      with_pty do |name|
        port = SerialPort::Port.new(name)
        port.finalize
        expect_raises(SerialPort::ClosedError) { port.to_unsafe }
        expect_raises(SerialPort::ClosedError) { port.open(:read_write) }
        port.finalize
      end
    end

    it "keeps a native descriptor copy usable after the original is released" do
      with_pty do |name|
        original = SerialPort::Port.new(name)
        copy = SerialPort::Port.copy_from(original.to_unsafe)
        copy.to_unsafe.should_not eq(original.to_unsafe)
        original.finalize
        copy.name.should eq(name)
        copy.reopenable?.should be_true
      end
    end

    it "duplicates the port into an independently owned, closed descriptor" do
      with_pty do |name|
        port = IdentifiedPort.new(1, name)
        copy = port.dup
        copy.class.should eq(SerialPort::Port)
        copy.to_unsafe.should_not eq(port.to_unsafe)
        copy.name.should eq(port.name)
        copy.closed?.should be_true
      end
    end

    it "handles missing metadata and closing an unopened port" do
      with_pty do |name|
        port = SerialPort::Port.new(name)
        port.usb_serial_number.should be_nil
        port.usb_ids.should be_nil
        port.usb_location.should be_nil
        port.usb_product.should be_nil
        port.usb_manufacturer.should be_nil
        port.bluetooth_address.should be_nil
        port.close.should be_false
      end
    end

    it "keeps the port closed when the PTY lacks modem control" do
      with_pty do |name|
        port = SerialPort::Port.new(name)
        begin
          port.open(:read_write)
          port.close.should be_true
        rescue ex : SerialPort::OSError
          ex.os_error_code.should eq(Errno::ENOTTY.value)
        end
        port.closed?.should be_true
      end
    end
  end
{% end %}

describe SerialPort::Port do
  it "rejects operations requiring an open port before native calls" do
    port = TestPort.new
    expect_raises(SerialPort::ClosedError) { port.discard(:both) }
    expect_raises(SerialPort::ClosedError) { port.write_up_to("hello") }
    {% for method in %w[read_up_to read_some read_nonblock] %}
      expect_raises(SerialPort::ClosedError) { port.{{ method.id }}(Bytes.new(1)) }
    {% end %}
    {% for method in %w[read_config handle signals start_break end_break drain bytes_available bytes_to_write] %}
      expect_raises(SerialPort::ClosedError) { port.{{ method.id }} }
    {% end %}
    expect_raises(SerialPort::ClosedError) { port.write_nonblock("hello") }
    expect_raises(SerialPort::ClosedError) { port.read_some(1, timeout: 2.minutes) }
    expect_raises(SerialPort::ClosedError) { port.baud_rate = 115200 }
    expect_raises(SerialPort::ClosedError) { port.data_bits = 8 }
    expect_raises(SerialPort::ClosedError) { port.stop_bits = 1 }
    expect_raises(SerialPort::ClosedError) { port.parity = :even }
    expect_raises(SerialPort::ClosedError) { port.rts = :on }
    expect_raises(SerialPort::ClosedError) { port.cts = :ignore }
    expect_raises(SerialPort::ClosedError) { port.dtr = :on }
    expect_raises(SerialPort::ClosedError) { port.dsr = :ignore }
    expect_raises(SerialPort::ClosedError) { port.xon_xoff = :in_out }
    expect_raises(SerialPort::ClosedError) { port.flow_control = :none }
  end

  it "rejects USB metadata access on a finalized port" do
    port = TestPort.new
    port.finalize
    expect_raises(SerialPort::ClosedError) { port.usb_ids }
    expect_raises(SerialPort::ClosedError) { port.usb_location }
  end

  it "rejects empty and unknown flags" do
    port = TestPort.new
    expect_raises(ArgumentError) { port.open(:none) }
    expect_raises(ArgumentError) { port.open(SerialPort::Mode.new(5)) }
    expect_raises(ArgumentError) { port.discard(:none) }
    expect_raises(ArgumentError) { port.discard(SerialPort::Buffer.new(5)) }
  end

  it "accepts combined flags but rejects masks containing unknown bits" do
    port = TestPort.new
    port.open(SerialPort::Mode::Read | SerialPort::Mode::Write).should be_true
    port.close
    events = SerialPort::Event::RxReady | SerialPort::Event::Error
    expect_raises(SerialPort::ClosedError) { port.wait(events) }
    expect_raises(SerialPort::ClosedError) { port.discard(SerialPort::Buffer::Input | SerialPort::Buffer::Output) }
    expect_raises(ArgumentError) { port.wait(SerialPort::Event.new(9)) }
    expect_raises(ArgumentError) { port.discard(SerialPort::Buffer.new(-1)) }
    expect_raises(ArgumentError) { port.open(SerialPort::Mode.new(-1)) }
  end

  it "validates events and timeout before waiting on a closed port" do
    port = TestPort.new
    expect_raises(ArgumentError) { port.wait(:none) }
    expect_raises(ArgumentError) { port.wait(SerialPort::Event.new(8)) }
    expect_raises(ArgumentError) { port.wait(:rx_ready, -1.second) }
    expect_raises(SerialPort::ClosedError) { port.wait(:rx_ready, 1.millisecond) }
  end

  it "skips empty transfers but still checks configuration access on a closed port" do
    port = TestPort.new
    {% for method in %w[read_fully read_nonblock read_available] %}
      port.{{ method.id }}(0).should be_empty
      port.{{ method.id }}(Bytes.empty).should eq(0)
    {% end %}
    port.write_fully("").should eq(0)
    expect_raises(SerialPort::ClosedError) { port.apply_config(SerialPort::Port::Config.new) }
    expect_raises(SerialPort::ClosedError) { port.update_config }
    expect_raises(SerialPort::ClosedError) { port.configure }
  end

  it "accepts empty buffers and rejects read-only destinations for every read" do
    port = TestPort.new
    {% for method in %w[read_up_to read_some read_nonblock] %}
      port.{{ method.id }}(0).should be_empty
      port.{{ method.id }}(Bytes.empty).should eq(0)
      port.{{ method.id }}("".to_slice).should eq(0)
      expect_raises(ArgumentError) { port.{{ method.id }}(-1) }
      expect_raises(ArgumentError) { port.{{ method.id }}("abc".to_slice) }
    {% end %}
    [nil, 1.nanosecond, 65535.milliseconds, 65536.milliseconds, 2.minutes].each do |timeout|
      port.read_some(0, timeout).should be_empty
    end
    port.write_up_to("", timeout: 2.minutes).should eq(0)
    port.write_nonblock(Bytes.empty).should eq(0)
    {% for method in %w[read_up_to read_some] %}
      expect_raises(ArgumentError, "Negative timeout") { port.{{ method.id }}(count: -1, timeout: -1.nanosecond) }
      expect_raises(ArgumentError, "Negative timeout") { port.{{ method.id }}(buffer: Bytes.empty, timeout: -1.nanosecond) }
    {% end %}
    expect_raises(ArgumentError) { port.write_up_to("", -1.nanosecond) }
  end

  it "formats port state without consulting a native descriptor" do
    port = TestPort.new
    port.to_s.should eq(port.inspect)
    port.open(:read)
    "Port: #{port}".should eq("Port: #<TestPort state=Open mode=Read>")
    port.finalize
    port.to_s.should eq(port.inspect)

    disconnected = DisconnectedPort.new("test")
    disconnected.open
    expect_raises(SerialPort::OSError) { disconnected.close }
    disconnected.to_s.should eq("#<DisconnectedPort state=CloseFailed>")
  end

  it "rejects snapshot reads on closed and retired ports" do
    port = TestPort.new
    expect_raises(SerialPort::ClosedError) { port.read_config }
    port.finalize
    expect_raises(SerialPort::ClosedError) { port.read_config }
  end

  it "rejects a null borrowed descriptor before copying" do
    expect_raises(ArgumentError, "Null") do
      SerialPort::Port.copy_from(Pointer(LibSerialPort::Port).null)
    end
  end

  it "rejects empty and NUL-containing port names before native lookup" do
    expect_raises(ArgumentError, "Empty") { SerialPort::Port.new("") }
    expect_raises(ArgumentError, "NUL") { SerialPort::Port.new("/dev/null\0ignored") }
  end

  it "can read copied ports after releasing the native list" do
    SerialPort::Port.to_a.each do |port|
      port.name.should_not be_empty
      port.description
      if port.transport.usb?
        if ids = port.usb_ids
          ids[:vendor_id].should be >= 0
          ids[:product_id].should be >= 0
        end
        if location = port.usb_location
          location[:bus].should be >= 0
          location[:address].should be >= 0
        end
      else
        port.usb_ids.should be_nil
        port.usb_location.should be_nil
      end
    end
  end
end

# Exercise the configuration block with real native snapshots and no device.
private class ConfigurationRecorder < TestPort
  property? fail_on_apply = false

  getter applied : SerialPort::Port::Config?

  getter reads = 0
  getter writes = 0
  getter snapshot = SerialPort::Port::Config.new

  def read_config : SerialPort::Port::Config
    @reads += 1
    snapshot.dup
  end

  protected def native_apply_config(config : SerialPort::Port::Config) : SerialPort::ReturnCode
    raise SerialPort::OSError.new("save failed", 5) if fail_on_apply?
    @writes += 1
    @applied = config.dup
    SerialPort::ReturnCode::Ok
  end
end

describe SerialPort::Port, "configuration" do
  it "rejects invalid snapshot keywords before reading, after checking port state" do
    port = ConfigurationRecorder.new
    expect_raises(SerialPort::ClosedError) { port.configure(baud_rate: -1) }
    port.open
    expect_raises(ArgumentError, "baud_rate") { port.configure(baud_rate: -1) }
    expect_raises(ArgumentError, "parity") { port.configure(baud_rate: 9600, parity: :invalid) }
    expect_raises(ArgumentError, "xon_xoff") { port.configure(xon_xoff: SerialPort::XonXoff.new(99)) }
    expect_raises(ArgumentError, "flow_control") { port.configure(flow_control: SerialPort::FlowControl.new(99)) }
    port.reads.should eq(0)
    port.applied.should be_nil
    port.configure do
      expect_raises(SerialPort::ConfigurationConflictError) { port.configure(baud_rate: -1) }
    end
    port.reads.should eq(1)
  end

  it "edits one snapshot with keyword settings before applying the block result" do
    port = ConfigurationRecorder.new
    port.open
    port.snapshot.baud_rate = 9600
    port.snapshot.data_bits = 8
    port.snapshot.flow_control = :rts_cts
    result = port.configure(baud_rate: 115200, parity: nil, flow_control: :none) do |settings|
      settings.matches?(baud_rate: 115200, data_bits: 8, cts: :ignore).should be_true
      port.writes.should eq(0)
      port.reads.should eq(1)
      expect_raises(SerialPort::ConfigurationConflictError) { port.update_config(data_bits: 7) }
      settings.rts = :on
      settings.baud_rate = 19200
      :ignored
    end
    result.should be_nil
    port.reads.should eq(1)
    port.writes.should eq(1)
    port.applied.should_not(be_nil).matches?(baud_rate: 19200, data_bits: 8, rts: :on, cts: :ignore).should be_true
  end

  it "validates combined configure arguments before reading or yielding" do
    port = ConfigurationRecorder.new
    expect_raises(SerialPort::ClosedError) { port.configure(baud_rate: -1) { fail "yielded" } }
    port.open
    expect_raises(ArgumentError, "baud_rate") { port.configure(baud_rate: -1) { fail "yielded" } }
    expect_raises(ArgumentError, "flow_control") do
      port.configure(flow_control: :none, rts: :on) { fail "yielded" }
    end
    port.reads.should eq(0)
    port.writes.should eq(0)
    port.configure do
      expect_raises(SerialPort::ConfigurationConflictError) { port.configure(baud_rate: 9600) { fail "yielded" } }
    end
    port.reads.should eq(1)
    port.writes.should eq(0)
  end

  it "does not write combined configure settings after cancellation or connection replacement" do
    port = ConfigurationRecorder.new
    port.open
    error = Exception.new("cancel")
    expect_raises(Exception) do
      port.configure(baud_rate: 9600) { raise error }
    end.should be(error)
    port.configure(baud_rate: 9600) { break }
    expect_raises(SerialPort::ClosedError) do
      port.configure(baud_rate: 9600) do
        port.close
        port.open
      end
    end
    port.reads.should eq(3)
    port.writes.should eq(0)
    port.configure(baud_rate: 4800) { |settings| settings.baud_rate.should eq(4800) }
    port.writes.should eq(1)
  end

  it "applies keyword settings and a flow-control preset to one snapshot" do
    port = ConfigurationRecorder.new
    expect_raises(SerialPort::ClosedError) { port.configure(baud_rate: 9600) }
    port.open
    port.snapshot.data_bits = 8
    port.configure(baud_rate: 115200, data_bits: nil, parity: :none, flow_control: :rts_cts)
    port.reads.should eq(1)
    settings = port.applied.should_not be_nil
    settings.baud_rate.should eq(115200)
    settings.data_bits.should eq(8)
    settings.parity.should eq(SerialPort::Parity::None)
    settings.rts.should eq(SerialPort::RTS::FlowControl)
    settings.cts.should eq(SerialPort::CTS::FlowControl)
    port.configure(flow_control: :none)
    port.reads.should eq(2)
    port.applied.should_not(be_nil).xon_xoff.should eq(SerialPort::XonXoff::Disabled)
  end

  it "ignores nil keywords and rejects conflicting handshake fields before reading" do
    port = ConfigurationRecorder.new
    port.open
    port.configure(parity: nil)
    {% for field, value in {rts: :off, cts: :ignore, dtr: :on, dsr: :ignore, xon_xoff: :disabled} %}
      expect_raises(ArgumentError) { port.configure(flow_control: :none, {{ field.id }}: {{ value }}) }
    {% end %}
    port.reads.should eq(0)
    port.applied.should be_nil
    port.configure do
      expect_raises(SerialPort::ConfigurationConflictError) { port.configure(parity: :even) }
    end
    port.configure(rts: :on, cts: :ignore)
    port.applied.should_not(be_nil).rts.should eq(SerialPort::RTS::On)
  end

  it "guards only the connection whose snapshot is being edited" do
    port = ConfigurationRecorder.new
    port.open
    expect_raises(SerialPort::ClosedError) do
      port.configure do |old|
        old.baud_rate = 9600
        port.close
        port.open
        port.update_config(baud_rate: 19200)
        port.applied.should_not(be_nil).baud_rate.should eq(19200)
        port.configure do |current|
          current.baud_rate = 115200
          expect_raises(SerialPort::ConfigurationConflictError) { port.update_config(data_bits: 8) }
        end
      end
    end
    port.applied.should_not(be_nil).baud_rate.should eq(115200)
    port.update_config(data_bits: 7)
    port.applied.should_not(be_nil).data_bits.should eq(7)
  end

  it "skips empty partial configurations only after validating the connection" do
    port = ConfigurationRecorder.new
    empty = SerialPort::Port::Config.new
    expect_raises(SerialPort::ClosedError) { port.apply_config(empty) }
    port.open
    port.apply_config(empty)
    port.update_config(&.parity=(nil))
    port.applied.should be_nil
    port.configure do
      expect_raises(SerialPort::ConfigurationConflictError) { port.apply_config(empty) }
    end
    expect_raises(SerialPort::ClosedError) do
      port.update_config do
        port.close
        port.open
      end
    end
    port.applied.should be_nil
  end

  it "validates empty keyword updates without applying a configuration" do
    port = ConfigurationRecorder.new
    expect_raises(SerialPort::ClosedError) { port.update_config }
    port.open
    port.update_config
    port.update_config(parity: nil, baud_rate: nil)
    port.applied.should be_nil
    port.reads.should eq(0)
    port.configure do
      expect_raises(SerialPort::ConfigurationConflictError) { port.update_config(parity: nil) }
    end
  end

  it "yields keyword-initialized partial settings and writes only the final changes" do
    port = ConfigurationRecorder.new
    port.open
    port.snapshot.stop_bits = 1
    result = port.update_config(baud_rate: 115200, parity: :none, data_bits: nil) do |changes|
      changes.baud_rate.should eq(115200)
      changes.parity.should eq(SerialPort::Parity::None)
      changes.data_bits.should be_nil
      changes.stop_bits.should be_nil
      port.writes.should eq(0)
      port.reads.should eq(0)
      changes.baud_rate = 9600
      changes.parity = nil
      changes.xon_xoff = :disabled
      :ignored
    end
    result.should be_nil
    port.reads.should eq(0)
    port.writes.should eq(1)
    changes = port.applied.should_not be_nil
    changes.matches?(baud_rate: 9600, xon_xoff: :disabled).should be_true
    changes.parity.should be_nil
    changes.stop_bits.should be_nil
  end

  it "performs no partial write if the block clears all keyword changes" do
    port = ConfigurationRecorder.new
    port.open
    port.update_config(baud_rate: 9600, rts: :off) do |changes|
      changes.clear
    end
    port.reads.should eq(0)
    port.writes.should eq(0)
  end

  it "validates combined update arguments before yielding or writing" do
    port = ConfigurationRecorder.new
    expect_raises(SerialPort::ClosedError) { port.update_config(baud_rate: -1) { fail "yielded" } }
    port.open
    expect_raises(ArgumentError, "baud_rate") { port.update_config(baud_rate: -1) { fail "yielded" } }
    expect_raises(ArgumentError, "parity") { port.update_config(parity: :invalid) { fail "yielded" } }
    port.reads.should eq(0)
    port.writes.should eq(0)
    port.configure do
      expect_raises(SerialPort::ConfigurationConflictError) { port.update_config(baud_rate: 9600) { fail "yielded" } }
    end
    port.writes.should eq(0)
  end

  it "does not write combined partial updates after cancellation or connection replacement" do
    port = ConfigurationRecorder.new
    port.open
    error = Exception.new("cancel")
    expect_raises(Exception) do
      port.update_config(baud_rate: 9600) { raise error }
    end.should be(error)
    port.update_config(baud_rate: 9600) { break }
    expect_raises(SerialPort::ClosedError) do
      port.update_config(baud_rate: 9600) do |changes|
        changes.clear
        port.close
        port.open
      end
    end
    port.reads.should eq(0)
    port.writes.should eq(0)
    port.update_config(baud_rate: 4800) { |changes| changes.baud_rate.should eq(4800) }
    port.writes.should eq(1)
  end

  it "applies keyword settings without reading a snapshot" do
    port = ConfigurationRecorder.new
    expect_raises(SerialPort::ClosedError) { port.update_config(baud_rate: 9600) }
    port.open
    port.update_config(xon_xoff: :disabled)
    port.applied.should_not(be_nil).xon_xoff.should eq(SerialPort::XonXoff::Disabled)
    port.update_config(baud_rate: 115200, data_bits: nil, parity: :even)
    changes = port.applied.should_not be_nil
    changes.baud_rate.should eq(115200)
    changes.parity.should eq(SerialPort::Parity::Even)
    changes.data_bits.should be_nil
    changes.xon_xoff.should be_nil
    port.reads.should eq(0)
    expect_raises(ArgumentError) { port.update_config(baud_rate: -1) }
    port.applied.should be(changes)
    port.configure do
      expect_raises(SerialPort::ConfigurationConflictError) { port.update_config(parity: :odd) }
    end
  end

  {% for method in %w[configure update_config] %}
    it "rejects closed and retired ports before yielding to {{ method.id }}" do
      port = ConfigurationRecorder.new
      yielded = false
      expect_raises(SerialPort::ClosedError) { port.{{ method.id }} { yielded = true } }
      port.finalize
      expect_raises(SerialPort::ClosedError) { port.{{ method.id }} { yielded = true } }
      yielded.should be_false
      port.reads.should eq(0)
    end

    it "does not save {{ method.id }} changes across a close or reopen" do
      [false, true].each do |reopen|
        port = ConfigurationRecorder.new
        port.open(:read_write)
        expect_raises(SerialPort::ClosedError) do
          port.{{ method.id }} do |changes|
            changes.baud_rate = 19200
            port.close
            port.open(:read_write) if reopen
          end
        end
        port.applied.should be_nil
      end
    end

    it "propagates save errors after {{ method.id }} completes" do
      port = ConfigurationRecorder.new
      port.open(:read_write)
      port.fail_on_apply = true
      expect_raises(SerialPort::OSError, "save failed") do
        port.{{ method.id }} { |changes| changes.data_bits = 8 }
      end
      port.applied.should be_nil
    end
  {% end %}

  {% for method in %w[configure update_config] %}
    it "rejects nested {{ method.id }} before yielding inside a snapshot" do
      port = ConfigurationRecorder.new
      port.open(:read_write)
      yielded = false
      expect_raises(SerialPort::ConfigurationConflictError) do
        port.configure do |outer|
          outer.data_bits = 8
          port.{{ method.id }} { yielded = true }
        end
      end
      yielded.should be_false
      port.applied.should be_nil
      port.configure { |settings| settings.baud_rate = 115200 }
      port.applied.should_not(be_nil).baud_rate.should eq(115200)
    end
  {% end %}

  it "rejects direct mutations while a snapshot is being edited" do
    port = ConfigurationRecorder.new
    port.open(:read_write)
    port.configure do |settings|
      expect_raises(SerialPort::ConfigurationConflictError) { port.baud_rate = 9600 }
      expect_raises(SerialPort::ConfigurationConflictError) { port.flow_control = :none }
      expect_raises(SerialPort::ConfigurationConflictError) { port.apply_config(settings) }
      settings.data_bits = 8
    end
    port.applied.should_not(be_nil).data_bits.should eq(8)
  end

  it "allows independent partial edits to compose" do
    port = ConfigurationRecorder.new
    port.open(:read_write)
    port.update_config do |outer|
      outer.data_bits = 8
      port.update_config(&.baud_rate=(115200))
      port.applied.should_not(be_nil).baud_rate.should eq(115200)
    end
    applied = port.applied.should_not be_nil
    applied.data_bits.should eq(8)
    applied.baud_rate.should be_nil
  end

  it "allows a snapshot within a partial update without retaining its write guard" do
    port = ConfigurationRecorder.new
    port.open(:read_write)
    port.update_config do |outer|
      outer.data_bits = 8
      port.configure do |snapshot|
        snapshot.baud_rate = 9600
        expect_raises(SerialPort::ConfigurationConflictError) { port.apply_config(outer) }
      end
      port.applied.should_not(be_nil).baud_rate.should eq(9600)
      port.update_config(&.stop_bits=(1))
      port.applied.should_not(be_nil).stop_bits.should eq(1)
    end
    port.applied.should_not(be_nil).data_bits.should eq(8)
  end

  it "releases the snapshot guard after a failed save" do
    port = ConfigurationRecorder.new
    port.open(:read_write)
    port.fail_on_apply = true
    expect_raises(SerialPort::OSError) { port.configure(&.data_bits=(8)) }
    port.fail_on_apply = false
    port.update_config(&.data_bits=(7))
    port.applied.should_not(be_nil).data_bits.should eq(7)
  end

  it "saves only assigned fields without fetching a separate snapshot" do
    recorder = ConfigurationRecorder.new
    recorder.open(:read_write)
    recorder.update_config(&.baud_rate=(115200))
    changes = recorder.applied.should_not be_nil
    changes.baud_rate.should eq(115200)
    changes.data_bits.should be_nil
    changes.parity.should be_nil
    changes.xon_xoff.should be_nil
    expect_raises(Exception, "cancel") do
      recorder.update_config do |config|
        config.data_bits = 7
        raise "cancel"
      end
    end
    recorder.applied.should be(changes)
    recorder.reads.should eq(0)
  end

  it "applies a fresh snapshot only on normal block completion" do
    recorder = ConfigurationRecorder.new
    recorder.open(:read_write)
    recorder.configure(&.baud_rate=(115200))
    expect_raises(Exception, "cancel") do
      recorder.configure do |config|
        config.baud_rate = 9600
        raise "cancel"
      end
    end
    recorder.applied.should_not(be_nil).baud_rate.should eq(115200)
  end
end
