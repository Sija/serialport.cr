require "./spec_helper"

{% if flag?(:unix) %}
  private class NonblockingWritePort < TestPort
    property result = 0
    property error = Errno::EAGAIN

    private def native_nonblocking_write(ptr, size)
      Errno.value = error
      result
    end
  end
{% end %}

describe SerialPort::Port, "write transfers" do
  {% if flag?(:unix) %}
    it "reports a full output buffer consistently across libserialport versions" do
      port = NonblockingWritePort.new
      port.open
      # 0.1.2 returns zero, while 0.1.1 reports SP_ERR_FAIL with EAGAIN.
      {0, SerialPort::ReturnCode::ErrFail.value}.each do |result|
        port.result = result
        port.write_nonblock("packet").should eq(0)
        port.write_byte_nonblock(42_u8).should be_false
      end
      port.result = 2
      port.write_nonblock("packet").should eq(2)
      port.close
    end

    it "preserves other write failures even with stale errno" do
      port = NonblockingWritePort.new
      port.open
      port.result = SerialPort::ReturnCode::ErrArg.value
      expect_raises(SerialPort::InvalidArgumentError) { port.write_nonblock("packet") }
      port.result = SerialPort::ReturnCode::ErrFail.value
      port.error = Errno::EIO
      error = expect_raises(SerialPort::OSError) { port.write_nonblock("packet") }
      error.os_error_code.should eq(Errno::EIO.value)
      port.close
    end
  {% end %}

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
