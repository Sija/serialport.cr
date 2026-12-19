require "./spec_helper"

describe SerialPort::Timeout do
  it "reserves zero for infinite waits and rounds fractional milliseconds up" do
    SerialPort::Timeout.milliseconds(Time::Span::ZERO).should eq(0_u32)
    SerialPort::Timeout.milliseconds(1.nanosecond).should eq(1_u32)
    SerialPort::Timeout.milliseconds(1.second + 1.nanosecond).should eq(1001_u32)
    SerialPort::Timeout.milliseconds(UInt32::MAX.milliseconds).should eq(UInt32::MAX)
    expect_raises(ArgumentError) { SerialPort::Timeout.milliseconds(-1.nanosecond) }
    expect_raises(ArgumentError) { SerialPort::Timeout.milliseconds(UInt32::MAX.milliseconds + 1.nanosecond) }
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
    it "duplicates the port into an independently owned, closed descriptor" do
      with_pty do |name|
        port = SerialPort::Port.new(name)
        copy = port.dup
        copy.to_unsafe.should_not eq(port.to_unsafe)
        copy.name.should eq(port.name)
        copy.closed?.should be_true
      end
    end

    it "rejects empty and unknown flags" do
      with_pty do |name|
        port = SerialPort::Port.new(name)
        expect_raises(ArgumentError) { port.open(:none) }
        expect_raises(ArgumentError) { port.open(LibSerialPort::Mode.new(5)) }
        expect_raises(ArgumentError) { port.flush(:none) }
        expect_raises(ArgumentError) { port.flush(LibSerialPort::Buffer.new(5)) }
      end
    end

    it "validates events and timeout before waiting on a closed port" do
      with_pty do |name|
        port = SerialPort::Port.new(name)
        expect_raises(ArgumentError) { port.wait(:none) }
        expect_raises(ArgumentError) { port.wait(LibSerialPort::Event.new(8)) }
        expect_raises(ArgumentError) { port.wait(:rxready, -1.second) }
        expect_raises(SerialPort::ArgumentError) { port.wait(:rxready, 1.millisecond) }
      end
    end

    it "handles missing metadata and closing an unopened port" do
      with_pty do |name|
        port = SerialPort::Port.new(name)
        port.usb_serial.should be_nil
        port.usb_product.should be_nil
        port.usb_manufacturer.should be_nil
        port.bluetooth_address.should be_nil
        port.close.should be_false
      end
    end

    it "accepts empty buffers and rejects read-only destinations for every read" do
      with_pty do |name|
        port = SerialPort::Port.new(name)
        {% for method in %w(blocking_read blocking_read_next nonblocking_read) %}
          port.{{method.id}}(0).should be_empty
          port.{{method.id}}(Bytes.empty).should eq(0)
          port.{{method.id}}("".to_slice).should eq(0)
          expect_raises(ArgumentError) { port.{{method.id}}(-1) }
          expect_raises(ArgumentError) { port.{{method.id}}("abc".to_slice) }
        {% end %}
        [Time::Span::ZERO, 1.nanosecond, 65535.milliseconds, 65536.milliseconds, 2.minutes].each do |timeout|
          port.blocking_read_next(0, timeout).should be_empty
        end
        port.blocking_write("", timeout: 2.minutes).should eq(0)
        port.nonblocking_write(Bytes.empty).should eq(0)
        expect_raises(ArgumentError) { port.blocking_read(1, -1.nanosecond) }
        expect_raises(ArgumentError) { port.blocking_write("", -1.nanosecond) }
      end
    end

    it "reports native argument errors for operations on a closed port" do
      with_pty do |name|
        port = SerialPort::Port.new(name)
        {% for method in %w(config handle signals start_break end_break drain input_waiting output_waiting) %}
          expect_raises(SerialPort::ArgumentError) { port.{{method.id}} }
        {% end %}
        expect_raises(SerialPort::ArgumentError) { port.nonblocking_write("hello") }
        expect_raises(SerialPort::ArgumentError) { port.blocking_read_next(1, timeout: 2.minutes) }
        expect_raises(SerialPort::ArgumentError) { port.parity = :even }
      end
    end

    it "keeps the port closed when the PTY lacks modem control" do
      with_pty do |name|
        port = SerialPort::Port.new(name)
        begin
          port.open(:read_write)
          port.close.should be_true
        rescue ex : SerialPort::OSError
          ex.code.should eq(Errno::ENOTTY.value)
        end
        port.closed?.should be_true
      end
    end
  end
{% end %}

describe SerialPort::Port do
  it "rejects empty and NUL-containing port names before native lookup" do
    expect_raises(ArgumentError, "Empty") { SerialPort::Port.new("") }
    expect_raises(ArgumentError, "NUL") { SerialPort::Port.new("/dev/null\0ignored") }
  end

  it "can read copied ports after releasing the native list" do
    SerialPort::Port.list.each do |port|
      port.name.should_not be_empty
      port.description
      port.transport
    end
  end

  it "exchanges binary data and closes on exceptions with a loopback plug" do
    name = ENV["SERIALPORT_LOOPBACK"]?
    pending!("Set SERIALPORT_LOOPBACK to a TX/RX loopback device") unless name
    opened = nil
    expect_raises(Exception, "finished") do
      SerialPort::Port.open(name) do |port|
        opened = port
        port.open(:read_write).should be_false
        port.handle
        port.configure do |config|
          config.baudrate = 9600
          config.bits = 8
          config.parity = :none
          config.stopbits = 1
          config.flowcontrol = :none
        end
        snapshot = port.config
        port.baudrate = 115200
        snapshot.baudrate.should eq(9600)
        port.config.baudrate.should eq(115200)
        port.flush
        port.blocking_write(Bytes[1, 0, 2], 1.second).should eq(3)
        buffer = Bytes.new(8)
        port.blocking_read(buffer, 250.milliseconds).should eq(3)
        buffer[0, 3].should eq(Bytes[1, 0, 2])
        port.nonblocking_read(buffer).should eq(0)
        port.blocking_write("OK", 1.second).should eq(2)
        port.blocking_read(2, 1.second).should eq("OK".to_slice)
        raise "finished"
      end
    end
    opened.not_nil!.closed?.should be_true
  end
end

# Exercise the configuration block with real native snapshots and no device.
private class ConfigurationRecorder
  include SerialPort::Port::Configuration

  getter saved : SerialPort::PortConfig?

  getter reads = 0

  def config : SerialPort::PortConfig
    @reads += 1
    SerialPort::PortConfig.new
  end

  def save(config : SerialPort::PortConfig) : Void
    @saved = config
  end
end

describe SerialPort::Port::Configuration do
  it "saves only assigned fields without reading the device" do
    recorder = ConfigurationRecorder.new
    recorder.update_config { |changes| changes.baudrate = 115200 }
    changes = recorder.saved.not_nil!
    changes.baudrate.should eq(115200)
    changes.bits.should eq(-1)
    changes.parity.should eq(LibSerialPort::Parity::INVALID)
    expect_raises(Exception, "cancel") do
      recorder.update_config do |config|
        config.bits = 7
        raise "cancel"
      end
    end
    recorder.saved.should be(changes)
    recorder.reads.should eq(0)
  end

  it "applies a fresh snapshot only on normal block completion" do
    recorder = ConfigurationRecorder.new
    recorder.configure { |config| config.baudrate = 115200 }
    expect_raises(Exception, "cancel") do
      recorder.configure do |config|
        config.baudrate = 9600
        raise "cancel"
      end
    end
    recorder.saved.not_nil!.baudrate.should eq(115200)
  end
end
