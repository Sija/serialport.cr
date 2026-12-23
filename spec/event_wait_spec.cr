require "./spec_helper"

{% if flag?(:unix) %}
  private class PipeWaitPort < TestPort
    getter handle_queries = 0

    def initialize(@fd : Int32)
      super()
    end

    private def native_get_handle(result : Handle*) : SerialPort::ReturnCode
      @handle_queries += 1
      result.value = @fd
      SerialPort::ReturnCode::Ok
    end
  end

  describe SerialPort::Port, "#wait" do
    it "polls the borrowed descriptor directly for finite waits" do
      IO.pipe do |reader, writer|
        port = PipeWaitPort.new(reader.fd)
        port.open
        expect_raises(ArgumentError) { port.wait(:none, 1.second) }
        expect_raises(ArgumentError) { port.wait(:rx_ready, Time::Span::ZERO) }
        port.handle_queries.should eq(0)
        Time.measure { port.wait(:rx_ready, 20.milliseconds) }.should be >= 15.milliseconds
        writer.write_byte(42_u8)
        writer.flush
        mask = SerialPort::Event::RxReady | SerialPort::Event::Error
        Time.measure { port.wait(mask, 2.seconds) }.should be < 1.second
        port.handle_queries.should eq(2)
        reader.read_byte.should eq(42_u8)
        port.close
      end
    end

    it "reports POLLNVAL as a bad descriptor rather than normal readiness" do
      port = PipeWaitPort.new(Int32::MAX)
      port.open
      error = expect_raises(SerialPort::OSError) { port.wait(:rx_ready, 1.second) }
      error.os_error_code.should eq(Errno::EBADF.value)
    ensure
      port.try(&.close)
    end

    it "polls the borrowed descriptor directly for indefinite waits" do
      IO.pipe do |reader, writer|
        port = PipeWaitPort.new(reader.fd)
        port.open
        writer.write_byte(42_u8)
        writer.flush
        port.wait(:rx_ready)
        port.handle_queries.should eq(1)
        reader.read_byte.should eq(42_u8)
        port.close
      end
    end
  end

  describe SerialPort::Port, "#wait_result" do
    it "distinguishes timeout, readable input and hangup without consuming data" do
      IO.pipe do |reader, writer|
        port = PipeWaitPort.new(reader.fd).tap(&.open(:read))
        port.wait_result(:rx_ready, 5.milliseconds).timeout?.should be_true
        writer.write_byte(42_u8)
        writer.flush
        port.wait_result(:rx_ready, 1.second).should eq(SerialPort::WaitStatus::RxReady)
        writer.close
        status = port.wait_result(:rx_ready, 1.second)
        status.rx_ready?.should be_true
        status.hangup?.should be_true
        status.timeout?.should be_false
        reader.read_byte.should eq(42_u8)
        port.wait_result(:rx_ready, 1.second).hangup?.should be_true
        port.close
      end
    end

    it "reports writable output and observes terminal errors even if not selected" do
      IO.pipe do |reader, writer|
        port = PipeWaitPort.new(writer.fd).tap(&.open(:write))
        port.wait_result(:tx_ready, 1.second).tx_ready?.should be_true
        reader.close
        status = port.wait_result(:tx_ready, 1.second)
        (status.error? || status.hangup?).should be_true
        status.timeout?.should be_false
        port.close
      end
    end

    it "validates selection, timeout and access mode before querying a handle" do
      port = PipeWaitPort.new(Int32::MAX)
      expect_raises(ArgumentError) { port.wait_result(:none, 1.second) }
      expect_raises(ArgumentError) { port.wait_result(:rx_ready, Time::Span::ZERO) }
      expect_raises(SerialPort::ClosedError) { port.wait_result(:rx_ready, 1.second) }
      port.open(:write)
      expect_raises(SerialPort::InvalidStateError) { port.wait_result(:rx_ready, 1.second) }
      port.handle_queries.should eq(0)
      error = expect_raises(SerialPort::OSError) { port.wait_result(:tx_ready, 1.second) }
      error.os_error_code.should eq(Errno::EBADF.value)
      port.close
    end
  end

  describe SerialPort::EventWait do
    it "maps all observed readiness and terminal flags independently" do
      entry = SerialPort::EventWait.descriptor(0, :rx_ready)
      entry.revents = 0x1d_i16 # POLLIN | POLLOUT | POLLERR | POLLHUP
      status = SerialPort::EventWait.status(entry)
      status.rx_ready?.should be_true
      status.tx_ready?.should be_true
      status.error?.should be_true
      status.hangup?.should be_true
      status.timeout?.should be_false
      entry.revents = 0_i16
      SerialPort::EventWait.status(entry).timeout?.should be_true
    end

    it "raises poll failures other than an interruption" do
      # An unmapped descriptor array makes poll fail with EFAULT everywhere.
      entry = SerialPort::EventWait.descriptor(0, :rx_ready)
      descriptors = Slice.new(Pointer(typeof(entry)).new(8_u64), 1)
      error = expect_raises(SerialPort::OSError) { SerialPort::EventWait.poll_now(descriptors) }
      error.os_error_code.should eq(Errno::EFAULT.value)
    end
  end
{% end %}

{% unless flag?(:unix) %}
  describe SerialPort::Port, "#wait_result" do
    it "reports unsupported status inspection without native work" do
      port = TestPort.new.tap(&.open(:read))
      expect_raises(SerialPort::UnsupportedOperationError) { port.wait_result(:rx_ready, 1.second) }
      port.close
    end
  end
{% end %}
