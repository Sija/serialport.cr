require "./spec_helper"

private class ReentrantConfig < SerialPort::Port::Config
  property on_read : Proc(Nil)?
  property on_write : Proc(Nil)?

  def baud_rate : Int32?
    on_read.try(&.call)
    super
  end

  def baud_rate=(value : Int32?) : Nil
    on_write.try(&.call)
    super
  end
end

private class ConfigReentryPort < TestPort
  getter writes = [] of UInt64
  getter reads = 0
  property snapshot : SerialPort::Port::Config = ReentrantConfig.new(baud_rate: 9600)

  def read_config : SerialPort::Port::Config
    @reads += 1
    snapshot
  end

  protected def native_apply_config(config : SerialPort::Port::Config) : SerialPort::ReturnCode
    @writes << open_generation
    SerialPort::ReturnCode::Ok
  end
end

describe SerialPort::Port, "configuration callback reentry" do
  {% for method in [:apply_config, :configure, :configure_block, :with_config] %}
    it "does not act on a replacement connection when extracting settings for {{ method.id }}" do
      [false, true].each do |reopen|
        port = ConfigReentryPort.new
        port.open
        settings = ReentrantConfig.new(baud_rate: 4800)
        settings.on_read = -> do
          port.close
          port.open if reopen
          nil
        end

        expect_raises(SerialPort::ClosedError, "Port connection changed") do
          {% if method == :configure_block %}
            port.configure(settings) { fail "yielded on a stale connection" }
          {% elsif method == :with_config %}
            port.with_config(settings) { fail "yielded on a stale connection" }
          {% else %}
            port.{{ method.id }}(settings)
          {% end %}
        end
        port.reads.should eq(0)
        port.writes.should be_empty
        port.open?.should eq(reopen)
      end
    end
  {% end %}

  it "does not yield a stale snapshot when assigning overrides changes the connection" do
    [false, true].each do |reopen|
      port = ConfigReentryPort.new
      port.open
      snapshot = ReentrantConfig.new(baud_rate: 9600)
      port.snapshot = snapshot
      snapshot.on_write = -> do
        port.close
        port.open if reopen
        nil
      end

      expect_raises(SerialPort::ClosedError, "Port connection changed") do
        port.configure(baud_rate: 4800) { fail "yielded on a stale connection" }
      end
      snapshot.on_write = nil
      port.writes.should be_empty
      port.open?.should eq(reopen)
      port.open unless port.open?
      # The configuration guard must release on exceptional exit.
      port.apply_config(SerialPort::Port::Config.new(baud_rate: 115200))
      port.writes.size.should eq(1)
    end
  end

  it "does not restore the original settings onto a connection replaced by a getter" do
    port = ConfigReentryPort.new
    port.open
    first = port.@open_generation.get
    original = ReentrantConfig.new(baud_rate: 9600)
    port.snapshot = original
    expect_raises(SerialPort::ClosedError, "Port connection changed") do
      port.with_config(baud_rate: 4800) do
        original.on_read = -> do
          port.close
          port.open
          nil
        end
      end
    end
    original.on_read = nil
    port.writes.should eq([first])
    port.open?.should be_true
  end
end
