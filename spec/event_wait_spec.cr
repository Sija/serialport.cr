require "./spec_helper"

{% if flag?(:unix) %}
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
    it "rounds a positive remainder up and caps long poll intervals" do
      SerialPort::EventWait.poll_ms(1.nanosecond).should eq(1)
      SerialPort::EventWait.poll_ms(1.millisecond + 1.nanosecond).should eq(2)
      SerialPort::EventWait.poll_ms(UInt32::MAX.milliseconds).should eq(Int32::MAX)
    end

    it "rounds up the remaining fraction after repeated interruptions until ready" do
      budget = 3.milliseconds + 1.nanosecond
      clock = PollClock.new(budget)
      intervals = [] of Int32
      SerialPort::EventWait.poll_until_ready(budget, deadline: clock) do |ms|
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
      SerialPort::EventWait.poll_until_ready(budget, deadline: clock) do |ms|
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
      SerialPort::EventWait.poll_until_ready(budget, deadline: clock) do |ms|
        intervals << ms
        fail "restarted expired wait" if intervals.size > 3
        clock.advance(ms.milliseconds)
        0
      end
      intervals.should eq([Int32::MAX, Int32::MAX, 1])
    end

    it "propagates poll failures other than interruption" do
      error = expect_raises(SerialPort::OSError) do
        SerialPort::EventWait.poll_until_ready(1.second) do
          Errno.value = Errno::EIO
          -1
        end
      end
      error.os_error_code.should eq(Errno::EIO.value)
    end
  end
{% end %}
