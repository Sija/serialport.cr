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

  private class PollClock
    def initialize(@remaining : Time::Span)
    end

    def advance(elapsed : Time::Span)
      @remaining -= elapsed
    end

    def remaining? : Time::Span?
      @remaining if @remaining.positive?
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

    it "rounds a positive remainder up and caps long poll intervals" do
      SerialPort::EventWait.poll_ms(1.nanosecond).should eq(1)
      SerialPort::EventWait.poll_ms(1.millisecond + 1.nanosecond).should eq(2)
      SerialPort::EventWait.poll_ms(UInt32::MAX.milliseconds).should eq(Int32::MAX)
    end

    it "charges time elapsed before the first poll against the deadline" do
      clock = PollClock.new(10.milliseconds)
      clock.advance(9.milliseconds + 1.nanosecond)
      intervals = [] of Int32
      ready = SerialPort::EventWait.poll_until_ready(clock) do |ms|
        intervals << ms
        1
      end
      ready.should be_true
      intervals.should eq([1])
    end

    it "skips polling when the deadline has already expired" do
      clock = PollClock.new(1.millisecond)
      clock.advance(1.millisecond)
      ready = SerialPort::EventWait.poll_until_ready(clock) do
        fail "polled after expiration"
      end
      ready.should be_false
    end

    it "rounds up the remaining fraction after repeated interruptions until ready" do
      budget = 3.milliseconds + 1.nanosecond
      clock = PollClock.new(budget)
      intervals = [] of Int32
      SerialPort::EventWait.poll_until_ready(clock) do |ms|
        intervals << ms
        if intervals.size <= 3
          clock.advance(1.millisecond)
          Errno.value = Errno::EINTR
          -1
        else
          1
        end
      end
      intervals.should eq([4, 3, 2, 1])
    end

    it "stops when repeated interruptions consume the original timeout" do
      budget = 3.milliseconds
      clock = PollClock.new(budget)
      intervals = [] of Int32
      SerialPort::EventWait.poll_until_ready(clock) do |ms|
        intervals << ms
        fail "restarted expired wait" if intervals.size > 3
        clock.advance(1.millisecond)
        Errno.value = Errno::EINTR
        -1
      end
      intervals.should eq([3, 2, 1])
    end

    it "consumes two capped intervals and the final millisecond exactly once" do
      budget = UInt32::MAX.milliseconds
      clock = PollClock.new(budget)
      intervals = [] of Int32
      SerialPort::EventWait.poll_until_ready(clock) do |ms|
        intervals << ms
        fail "restarted expired wait" if intervals.size > 3
        clock.advance(ms.milliseconds)
        0
      end
      intervals.should eq([Int32::MAX, Int32::MAX, 1])
    end

    it "retries indefinite waits with the same infinite interval" do
      intervals = [] of Int32
      SerialPort::EventWait.poll_until_ready(nil) do |ms|
        intervals << ms
        fail "indefinite wait did not return on readiness" if intervals.size > 3
        if intervals.size < 3
          Errno.value = Errno::EINTR
          -1
        else
          1
        end
      end
      intervals.should eq([-1, -1, -1])
    end

    it "propagates poll failures other than interruption" do
      {SerialPort::Deadline.new(1.second), nil}.each do |deadline|
        error = expect_raises(SerialPort::OSError) do
          SerialPort::EventWait.poll_until_ready(deadline) do
            Errno.value = Errno::EIO
            -1
          end
        end
        error.os_error_code.should eq(Errno::EIO.value)
      end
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
