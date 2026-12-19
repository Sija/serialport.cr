require "./spec_helper"

describe SerialPort::Port, "write transfers" do
  it "accepts empty strings and slices without an open connection" do
    port = TestPort.new
    {"", Bytes.empty, Bytes.new(0)}.each do |data|
      port.write_up_to(data, 1.millisecond).should eq(0)
      port.write_nonblock(data).should eq(0)
    end
  end

  it "validates the timeout before checking transfer size or connection state" do
    port = TestPort.new
    {"", Bytes.empty, "\0é", "\0é".to_slice}.each do |data|
      expect_raises(ArgumentError, "Zero timeout") { port.write_up_to(data, Time::Span::ZERO) }
      expect_raises(ArgumentError, "Negative timeout") { port.write_up_to(data, -1.nanosecond) }
    end
  end

  it "requires an open connection for nonempty strings and byte slices" do
    port = TestPort.new
    {"\0é", "\0é".to_slice, Bytes[0, 255]}.each do |data|
      expect_raises(SerialPort::ClosedError) { port.write_up_to(data) }
      expect_raises(SerialPort::ClosedError) { port.write_nonblock(data) }
    end
  end
end
