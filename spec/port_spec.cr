require "./spec_helper"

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
        port = SerialPort::Port.new(name)
        copy = port.dup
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
    {% for method in %w[read_config handle signals start_break end_break] %}
      expect_raises(SerialPort::ClosedError) { port.{{ method.id }} }
    {% end %}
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
  end

  it "accepts combined flags but rejects masks containing unknown bits" do
    port = TestPort.new
    port.open(SerialPort::Mode::Read | SerialPort::Mode::Write).should be_true
    port.close
    expect_raises(ArgumentError) { port.open(SerialPort::Mode.new(-1)) }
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
