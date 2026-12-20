require "./spec_helper"

describe SerialPort::DeadlineExceededError do
  it "captures a budget and elapsed duration without transfer progress" do
    error = SerialPort::DeadlineExceededError.new(duration: 1.second, elapsed: 2.seconds)
    error.duration.should eq(1.second)
    error.elapsed.should eq(2.seconds)
    error.message.should eq("Deadline exceeded")
    error.should be_a(IO::TimeoutError)
  end

  it "rejects timing metadata inconsistent with an expired budget" do
    expect_raises(ArgumentError) { SerialPort::DeadlineExceededError.new(Time::Span::ZERO, 1.second) }
    expect_raises(ArgumentError) { SerialPort::DeadlineExceededError.new(-1.second, 1.second) }
    expect_raises(ArgumentError) { SerialPort::DeadlineExceededError.new(1.second, -1.second) }
    expect_raises(ArgumentError) { SerialPort::DeadlineExceededError.new(1.second, 1.millisecond) }
    SerialPort::DeadlineExceededError.new(1.second, 1.second).elapsed.should eq(1.second)
  end
end

describe SerialPort::InvalidStateError do
  it "groups state-specific failures without including unsupported or native errors" do
    SerialPort::ClosedError.new.should be_a(SerialPort::InvalidStateError)
    SerialPort::ConfigurationConflictError.new.should be_a(SerialPort::InvalidStateError)
    SerialPort::InvalidStateError.new.should be_a(SerialPort::Error)
    SerialPort::InvalidStateError.new.should be_a(SerialPort::Failure)
    SerialPort::UnsupportedOperationError.new.should_not be_a(SerialPort::InvalidStateError)
    SerialPort::NotSupportedError.new.should_not be_a(SerialPort::InvalidStateError)
  end
end

describe SerialPort::NativeError do
  it "preserves the concrete exception type, return code and message" do
    {
      SerialPort::ReturnCode::ErrArg  => SerialPort::InvalidArgumentError,
      SerialPort::ReturnCode::ErrSupp => SerialPort::NotSupportedError,
      SerialPort::ReturnCode::ErrMem  => SerialPort::MemoryAllocationError,
    }.each do |status, type|
      error = expect_raises(SerialPort::NativeError) { SerialPort.check!(status) }
      error.class.should eq(type)
      error.return_code.should eq(status)
      error.message.should_not be_nil
    end

    status = SerialPort::ReturnCode.new(-99)
    error = expect_raises(SerialPort::NativeError) { SerialPort.check!(status) }
    error.class.should eq(SerialPort::NativeError)
    error.return_code.should eq(status)
    error.message.should eq("libserialport error -99")
  end

  {% unless flag?(:win32) %}
    it "captures the native OS error code and message independently" do
      # libserialport reads errno on Unix. Supply deterministic errors without
      # opening a device, and change errno before inspecting the first exception.
      first_message = Errno::EACCES.message
      second_message = Errno::ENOENT.message
      first = expect_raises(SerialPort::OSError) do
        Errno.value = Errno::EACCES
        SerialPort.check!(SerialPort::ReturnCode::ErrFail)
      end
      second = expect_raises(SerialPort::OSError) do
        Errno.value = Errno::ENOENT
        SerialPort.check!(SerialPort::ReturnCode::ErrFail)
      end

      first.return_code.should eq(SerialPort::ReturnCode::ErrFail)
      first.os_error_code.should eq(Errno::EACCES.value)
      first.message.should eq("#{first_message} (#{Errno::EACCES.value})")
      second.os_error_code.should eq(Errno::ENOENT.value)
      second.message.should eq("#{second_message} (#{Errno::ENOENT.value})")
    end
  {% end %}
end
