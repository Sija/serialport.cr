require "./spec_helper"

private def loopback_name : String
  ENV["SERIALPORT_LOOPBACK"]? || pending!("Set SERIALPORT_LOOPBACK to a TX/RX loopback device")
end

private def prepare_transfer(port : SerialPort::Port)
  port.configure do |config|
    config.baudrate = 115200
    config.bits = 8
    config.parity = :none
    config.stopbits = 1
    config.flowcontrol = :none
  end
  port.flush
end

describe "serial loopback" do
  it "closes after exceptions and can reopen the same port" do
    name = loopback_name
    opened = nil
    expect_raises(Exception, "finished") do
      SerialPort::Port.open(name) do |port|
        opened = port
        port.open(:read_write).should be_false
        port.handle
        port.dup.closed?.should be_true
        raise "finished"
      end
    end
    port = opened.not_nil!
    port.closed?.should be_true
    begin
      port.open(:read_write).should be_true
    ensure
      port.close
    end
  end

  it "keeps snapshots independent and preserves settings across partial updates" do
    SerialPort::Port.open(loopback_name) do |port|
      port.configure do |config|
        config.baudrate = 9600
        config.bits = 8
        config.parity = :none
        config.stopbits = 1
        config.flowcontrol = :none
      end
      port.xon_xoff = :inout
      snapshot = port.config
      port.baudrate = 115200
      snapshot.baudrate.should eq(9600)
      port.config.baudrate.should eq(115200)
      port.update_config { |changes| changes.baudrate = 9600 }
      current = port.config
      current.baudrate.should eq(9600)
      current.xon_xoff.should eq(LibSerialPort::XonXoff::INOUT)
      current.bits.should eq(snapshot.bits)
      current.parity.should eq(snapshot.parity)
      current.stopbits.should eq(snapshot.stopbits)
    end
  end

  it "receives successive bytes through one native event registration" do
    SerialPort::Port.open(loopback_name) do |port|
      prepare_transfer(port)
      buffer = Bytes.new(1)
      SerialPort::EventSet.open do |events|
        events.add(port, :rxready)
        Bytes[0x00, 0x55, 0xff].each do |byte|
          port.blocking_write(Bytes[byte], 1.second).should eq(1)
          events.wait(1.second)
          port.nonblocking_read(buffer).should eq(1)
          buffer[0].should eq(byte)
        end
      end
      port.opened?.should be_true
    end
  end

  it "waits for input and handles partial and binary transfers" do
    SerialPort::Port.open(loopback_name) do |port|
      prepare_transfer(port)
      port.blocking_write(Bytes[1, 0, 2], 1.second).should eq(3)
      port.wait(:rxready, 1.second)
      port.input_waiting.should be > 0
      buffer = Bytes.new(8)
      port.blocking_read(buffer, 250.milliseconds).should eq(3)
      buffer[0, 3].should eq(Bytes[1, 0, 2])
      port.nonblocking_read(buffer).should eq(0)
      port.blocking_write("OK", 1.second).should eq(2)
      port.blocking_read(2, 1.second).should eq("OK".to_slice)
    end
  end
end
