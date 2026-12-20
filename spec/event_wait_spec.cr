require "./spec_helper"

{% if flag?(:unix) %}
  describe SerialPort::EventWait do
    it "rounds a positive remainder up and caps long poll intervals" do
      SerialPort::EventWait.poll_ms(1.nanosecond).should eq(1)
      SerialPort::EventWait.poll_ms(1.millisecond + 1.nanosecond).should eq(2)
      SerialPort::EventWait.poll_ms(UInt32::MAX.milliseconds).should eq(Int32::MAX)
    end

    it "retries only interrupted polls and never passes the infinite sentinel" do
      calls = 0
      SerialPort::EventWait.poll_until_ready(1.second) do |ms|
        ms.should be > 0
        calls += 1
        if calls <= 3
          Errno.value = Errno::EINTR
          -1
        else
          1
        end
      end
      calls.should eq(4)
    end

    it "stops after the original timeout even when interrupted" do
      calls = 0
      SerialPort::EventWait.poll_until_ready(20.milliseconds) do
        calls += 1
        fail "restarted expired wait" if calls > 3
        sleep 21.milliseconds if calls == 3
        Errno.value = Errno::EINTR
        -1
      end
      calls.should eq(3)
    end

    it "continues a long wait after a capped interval times out" do
      intervals = [] of Int32
      SerialPort::EventWait.poll_until_ready(UInt32::MAX.milliseconds) do |ms|
        intervals << ms
        intervals.size < 3 ? 0 : 1
      end
      intervals.should eq([Int32::MAX] * 3)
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
