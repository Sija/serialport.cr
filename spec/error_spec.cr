require "./spec_helper"

describe SerialPort::Failure do
  it "rescues serial, transfer and deadline failures without catching unrelated errors" do
    {SerialPort::ClosedError.new, SerialPort::TransferTimeoutError.new(:read, 0, 4), SerialPort::IncompleteTransferError.new(:write, 1, 2), SerialPort::DeadlineExceededError.new(1.second, 2.seconds)}.each do |error|
      caught = begin
        raise error
      rescue ex : SerialPort::Failure
        ex
      end
      caught.should be(error)
    end
    {ArgumentError.new, IO::Error.new, IO::TimeoutError.new}.each do |error|
      raise error
    rescue SerialPort::Failure
      fail "Unexpectedly rescued #{error.class}"
    rescue ex
      ex.should be(error)
    end
  end
end

describe SerialPort::DeadlineExceededError do
  it "captures a budget and elapsed duration without transfer progress" do
    error = SerialPort::DeadlineExceededError.new(duration: 1.second, elapsed: 2.seconds)
    error.duration.should eq(1.second)
    error.elapsed.should eq(2.seconds)
    error.message.should eq("Deadline exceeded")
    error.should be_a(IO::TimeoutError)
    error.should_not be_a(SerialPort::TransferFailure)
  end

  it "rejects timing metadata inconsistent with an expired budget" do
    expect_raises(ArgumentError) { SerialPort::DeadlineExceededError.new(Time::Span::ZERO, 1.second) }
    expect_raises(ArgumentError) { SerialPort::DeadlineExceededError.new(-1.second, 1.second) }
    expect_raises(ArgumentError) { SerialPort::DeadlineExceededError.new(1.second, -1.second) }
    expect_raises(ArgumentError) { SerialPort::DeadlineExceededError.new(1.second, 1.millisecond) }
    SerialPort::DeadlineExceededError.new(1.second, 1.second).elapsed.should eq(1.second)
  end
end

describe SerialPort::TransferFailure do
  it "owns the received prefix even when constructed directly" do
    buffer = Bytes[1, 2, 3, 4]
    error = SerialPort::TransferTimeoutError.new(:read, 2, 4, partial: buffer[0, 2])
    buffer.fill(0_u8)
    error.partial.should eq(Bytes[1, 2])
  end

  it "rejects inconsistent progress metadata in both transfer failures" do
    {% for type in [SerialPort::TransferTimeoutError, SerialPort::IncompleteTransferError] %}
      expect_raises(ArgumentError, "Expected byte count must be positive") { {{ type }}.new(:read, 0, 0) }
      expect_raises(ArgumentError, "Expected byte count must be positive") { {{ type }}.new(:read, 0, -1) }
      expect_raises(ArgumentError, "Transferred byte count must be nonnegative and less than expected") { {{ type }}.new(:read, -1, 2) }
      expect_raises(ArgumentError, "Transferred byte count must be nonnegative and less than expected") { {{ type }}.new(:write, 2, 2) }
      expect_raises(ArgumentError, "Transferred byte count must be nonnegative and less than expected") { {{ type }}.new(:write, 3, 2) }
      expect_raises(ArgumentError, "Write failures cannot include partial read data") { {{ type }}.new(:write, 1, 2, Bytes[1]) }
      expect_raises(ArgumentError, "Write failures cannot include partial read data") { {{ type }}.new(:write, 0, 2, Bytes.empty) }
      expect_raises(ArgumentError, "Partial byte count must match transferred count") { {{ type }}.new(:read, 1, 2, Bytes.empty) }
      expect_raises(ArgumentError, "Partial byte count must match transferred count") { {{ type }}.new(:read, 0, 2, Bytes[1]) }
      expect_raises(ArgumentError, "Invalid transfer operation") { {{ type }}.new(SerialPort::TransferFailure::Operation.new(99), 0, 2) }

      {{ type }}.new(:read, 0, 2, Bytes.empty).partial.should eq(Bytes.empty)
      {{ type }}.new(:read, 1, 2, Bytes[1]).partial.should eq(Bytes[1])
      {{ type }}.new(:read, 1, 2).partial.should be_nil
      {{ type }}.new(:write, 1, 2).remaining.should eq(1)
    {% end %}
  end

  it "exposes exact transfer progress through a shared rescue boundary" do
    operation = SerialPort::TransferTimeoutError::Operation::Read
    error = SerialPort::TransferTimeoutError.new(operation, 1, 4)
    begin
      raise error
    rescue ex : SerialPort::TransferFailure
      ex.should be(error)
      ex.operation.should eq(SerialPort::TransferFailure::Operation::Read)
      ex.remaining.should eq(3)
      ex.should be_a(IO::TimeoutError)
      ex.should be_a(SerialPort::Failure)
    end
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
