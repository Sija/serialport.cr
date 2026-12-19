require "./spec_helper"

private def loopback_name : String
  ENV["SERIALPORT_LOOPBACK"]? || pending!("Set SERIALPORT_LOOPBACK to a TX/RX loopback device")
end

private def prepare_transfer(port : SerialPort::Port)
  port.configure do |config|
    config.baud_rate = 115200
    config.data_bits = 8
    config.parity = :none
    config.stop_bits = 1
    config.flow_control = :none
  end
  port.discard(:both)
end

# On Windows, an error can wake an RX wait before any bytes arrive.
private def wait_for_input(timeout : Time::Span = 1.second, & : Time::Span -> Bool)
  deadline = Time.instant + timeout
  loop do
    remaining = deadline - Time.instant
    raise IO::TimeoutError.new("Timed out waiting for loopback input") unless remaining.positive?
    return if yield remaining
  end
end

describe "loopback input deadline" do
  it "retries an early wakeup with only the remaining time" do
    waits = [] of Time::Span
    wait_for_input do |remaining|
      waits << remaining
      sleep 1.millisecond if waits.size == 1
      waits.size == 2
    end
    waits.size.should eq(2)
    waits.last.should be < waits.first
    waits.last.should be > Time::Span::ZERO
  end

  it "never passes an expired timeout to a native wait" do
    expect_raises(IO::TimeoutError) do
      wait_for_input(Time::Span::ZERO) { fail "Unexpected wait" }
    end
  end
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
    port = opened.should_not be_nil
    port.closed?.should be_true
    copy = port.open(:read_write, &.dup)
    copy.closed?.should be_true
    copy.name.should eq(port.name)
    port.closed?.should be_true
  end

  it "keeps snapshots independent and preserves settings across partial updates" do
    SerialPort::Port.open(loopback_name) do |port|
      port.configure do |config|
        config.baud_rate = 9600
        config.data_bits = 8
        config.parity = :none
        config.stop_bits = 1
        config.flow_control = :none
      end
      port.with_config do |connection|
        connection.baud_rate = 115200
        connection.read_config.baud_rate.should eq(115200)
      end
      port.read_config.baud_rate.should eq(9600)
      port.xon_xoff = :in_out
      snapshot = port.read_config
      port.baud_rate = 115200
      snapshot.baud_rate.should eq(9600)
      port.read_config.baud_rate.should eq(115200)
      port.update_config(&.baud_rate=(9600))
      current = port.read_config
      current.baud_rate.should eq(9600)
      current.xon_xoff.should eq(SerialPort::XonXoff::InOut)
      current.data_bits.should eq(snapshot.data_bits)
      current.parity.should eq(snapshot.parity)
      current.stop_bits.should eq(snapshot.stop_bits)
    end
  end

  it "receives successive bytes through one native event registration" do
    SerialPort::Port.open(loopback_name) do |port|
      prepare_transfer(port)
      buffer = Bytes.new(1)
      SerialPort::EventSet.open do |events|
        events.add(port, :rx_ready)
        Bytes[0x00, 0x55, 0xff].each do |byte|
          port.write_up_to(Bytes[byte], 1.second).should eq(1)
          wait_for_input do |remaining|
            events.wait(remaining)
            port.read_nonblock(buffer) == 1
          end
          buffer[0].should eq(byte)
        end
      end
      port.open?.should be_true
    end
  end

  it "waits for input and handles partial and binary transfers" do
    SerialPort::Port.open(loopback_name) do |port|
      prepare_transfer(port)
      port.write_up_to(Bytes[1, 0, 2], 1.second).should eq(3)
      wait_for_input do |remaining|
        port.wait(:rx_ready, remaining)
        port.bytes_available > 0
      end
      buffer = Bytes.new(8)
      port.read_up_to(buffer, 250.milliseconds).should eq(3)
      buffer[0, 3].should eq(Bytes[1, 0, 2])
      port.read_nonblock(buffer).should eq(0)
      port.write_fully("OK", 1.second).should eq(2)
      port.read_up_to(2, 1.second).should eq("OK".to_slice)
      port.write_fully(Bytes[0, 255], 1.second).should eq(2)
      port.read_fully(buffer[0, 2], 1.second).should eq(2)
      buffer[0, 2].should eq(Bytes[0, 255])
    end
  end
end
