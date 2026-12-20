require "./spec_helper"

{% if flag?(:unix) %}
  require "c/sys/select"

  # Return controlled descriptor values without invoking FD_SET with an invalid
  # descriptor. TestPort's null native descriptor is rejected before that call.
  private class SelectDescriptorPort < TestPort
    property fd = 0
    getter handle_queries = 0

    private def native_get_handle(result : Handle*) : SerialPort::ReturnCode
      @handle_queries += 1
      result.value = @fd
      SerialPort::ReturnCode::Ok
    end
  end

  describe SerialPort::Port, "blocking transfer descriptor limits" do
    it "rejects descriptors outside the native select range before transferring" do
      port = SelectDescriptorPort.new
      port.open
      limit = sizeof(LibC::FdSet) * 8

      {-1, limit, Int32::MAX}.each do |fd|
        port.fd = fd
        {% for method in [:read_up_to, :read_some, :read_fully] %}
          expect_raises(SerialPort::UnsupportedOperationError, "FD_SETSIZE") { port.{{ method.id }}(1, 1.millisecond) }
          expect_raises(SerialPort::UnsupportedOperationError, "FD_SETSIZE") { port.{{ method.id }}(Bytes.new(1), 1.millisecond) }
        {% end %}
        expect_raises(SerialPort::UnsupportedOperationError, "FD_SETSIZE") { port.write_up_to("a") }
        expect_raises(SerialPort::UnsupportedOperationError, "FD_SETSIZE") { port.write_fully(Bytes[42]) }
      end
      port.close
    end

    it "allows descriptors at either end of the select range to reach the native operation" do
      port = SelectDescriptorPort.new
      port.open
      {0, sizeof(LibC::FdSet) * 8 - 1}.each do |fd|
        port.fd = fd
        # The real native operation rejects TestPort's null descriptor.
        expect_raises(SerialPort::InvalidArgumentError) { port.read_up_to(1) }
        expect_raises(SerialPort::InvalidArgumentError) { port.read_some(Bytes.new(1)) }
        expect_raises(SerialPort::InvalidArgumentError) { port.write_up_to("a") }
      end
      port.handle_queries.should eq(6)
      port.close
    end

    it "skips the descriptor check for empty transfers and nonblocking I/O" do
      port = SelectDescriptorPort.new
      port.fd = sizeof(LibC::FdSet) * 8
      port.open
      port.read_up_to(0).should be_empty
      port.read_some(Bytes.empty).should eq(0)
      port.write_up_to("").should eq(0)
      expect_raises(SerialPort::InvalidArgumentError) { port.read_nonblock(1) }
      expect_raises(SerialPort::InvalidArgumentError) { port.write_nonblock("a") }
      port.handle_queries.should eq(0)
      port.close
    end
  end
{% end %}
