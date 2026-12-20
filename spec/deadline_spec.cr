require "./spec_helper"

describe SerialPort::Deadline do
  it "rejects nonpositive durations" do
    {Time::Span::ZERO, -1.nanosecond, Time::Span::MIN}.each do |duration|
      expect_raises(ArgumentError, "Deadline duration must be positive") do
        SerialPort::Deadline.new(duration)
      end
    end
  end

  it "returns the remaining positive duration using one time budget" do
    duration = 1.hour
    before = Time.instant
    deadline = SerialPort::Deadline.new(duration)
    first = deadline.remaining
    second = deadline.remaining?.should_not be_nil
    after = Time.instant

    first.should be <= duration
    second.should be <= first
    second.should be >= duration - (after - before)
    second.should be > Time::Span::ZERO
    deadline.expired?.should be_false
  end

  it "reports the original budget and monotonic elapsed time" do
    duration = 1.hour
    before = Time.instant
    deadline = SerialPort::Deadline.new(duration)
    first = deadline.elapsed
    second = deadline.elapsed

    deadline.duration.should eq(duration)
    first.should be >= Time::Span::ZERO
    second.should be >= first
    second.should be <= before.elapsed
  end

  it "limits each remaining timeout without extending the original budget" do
    deadline = SerialPort::Deadline.new(1.hour)
    deadline.remaining(max: 100.milliseconds).should eq(100.milliseconds)
    deadline.remaining(max: 1.nanosecond).should eq(1.nanosecond)

    before = deadline.remaining
    capped = deadline.remaining(max: 2.hours)
    after = deadline.remaining
    capped.should be <= before
    capped.should be >= after
    deadline.duration.should eq(1.hour)
  end

  it "optionally caps each remaining timeout without extending the original budget" do
    deadline = SerialPort::Deadline.new(1.hour)
    deadline.remaining?(max: 100.milliseconds).should eq(100.milliseconds)
    deadline.remaining?(max: 1.nanosecond).should eq(1.nanosecond)

    before = deadline.remaining
    capped = deadline.remaining?(max: 2.hours).should_not be_nil
    after = deadline.remaining
    capped.should be <= before
    capped.should be >= after
    deadline.duration.should eq(1.hour)
  end

  it "accepts optional limits without disabling the original deadline" do
    deadline = SerialPort::Deadline.new(Time::Span::MAX)
    [nil, 1.millisecond].each do |limit|
      before = deadline.remaining
      strict = deadline.remaining(max: limit)
      optional = deadline.remaining?(max: limit).should_not be_nil
      if limit
        strict.should eq(limit)
        optional.should eq(limit)
      else
        strict.should be <= before
        optional.should be <= strict
        optional.should be >= deadline.remaining
      end
    end
  end

  it "rejects a nonpositive limit" do
    deadline = SerialPort::Deadline.new(1.hour)
    {Time::Span::ZERO, -1.nanosecond, Time::Span::MIN}.each do |max|
      expect_raises(ArgumentError, "Deadline limit must be positive") do
        deadline.remaining(max: max)
      end
      expect_raises(ArgumentError, "Deadline limit must be positive") do
        deadline.remaining?(max: max)
      end
    end
  end

  it "supports the largest positive span without overflowing an absolute timestamp" do
    duration = Time::Span::MAX
    before = Time.instant
    deadline = SerialPort::Deadline.new(duration)
    remaining = deadline.remaining
    remaining.should be <= duration
    remaining.should be >= duration - before.elapsed
  end

  it "inspects the budget and remaining time without exposing the clock timestamp" do
    deadline = SerialPort::Deadline.new(1.hour)
    inspection = deadline.inspect
    inspection.should start_with("#<SerialPort::Deadline duration=#{deadline.duration} remaining=")
    inspection.should end_with(">")
    inspection.should_not contain("Time::Instant")
  end

  it "inspects an expired budget without raising" do
    duration = 1.nanosecond
    deadline = SerialPort::Deadline.new(duration)
    while deadline.elapsed < duration
      Fiber.yield
    end
    deadline.inspect.should eq("#<SerialPort::Deadline duration=#{duration} expired=true>")
  end

  it "captures immutable timing metadata when the shared budget expires" do
    duration = 1.nanosecond
    deadline = SerialPort::Deadline.new(duration)
    while deadline.elapsed < duration
      Fiber.yield
    end

    before = deadline.elapsed
    error = expect_raises(SerialPort::DeadlineExceededError, "Deadline exceeded") do
      deadline.remaining
    end
    error.duration.should eq(duration)
    error.elapsed.should be >= before
    error.elapsed.should be <= deadline.elapsed

    captured = error.elapsed
    while deadline.elapsed <= captured
      Fiber.yield
    end
    error.elapsed.should eq(captured)

    before = deadline.elapsed
    capped_error = expect_raises(SerialPort::DeadlineExceededError) do
      deadline.remaining(max: 1.second)
    end
    capped_error.duration.should eq(duration)
    capped_error.elapsed.should be >= before
    capped_error.elapsed.should be <= deadline.elapsed
  end

  it "never supplies zero or an indefinite timeout after expiration" do
    duration = 1.nanosecond
    deadline = SerialPort::Deadline.new(duration)
    after = Time.instant
    # Observe the monotonic clock independently rather than depending on an
    # arbitrary sleep duration or the deadline's own expiration calculation.
    while after.elapsed <= duration
      Fiber.yield
    end

    deadline.expired?.should be_true
    deadline.duration.should eq(duration)
    deadline.elapsed.should be > duration
    deadline.remaining?.should be_nil
    error = expect_raises(SerialPort::DeadlineExceededError, "Deadline exceeded") { deadline.remaining }
    error.should be_a(IO::TimeoutError)
    error.should_not be_a(SerialPort::TransferFailure)
    caught = begin
      deadline.remaining
    rescue ex : SerialPort::Failure
      ex
    end
    caught.should be_a(SerialPort::DeadlineExceededError)
    expect_raises(SerialPort::DeadlineExceededError) { deadline.remaining(max: nil) }
    deadline.remaining?(max: nil).should be_nil
    expect_raises(SerialPort::DeadlineExceededError) { deadline.remaining(max: 1.second) }
    deadline.remaining?(max: 1.second).should be_nil
    expect_raises(ArgumentError, "Deadline limit must be positive") do
      deadline.remaining?(max: Time::Span::ZERO)
    end
    expect_raises(ArgumentError, "Deadline limit must be positive") do
      deadline.remaining(max: Time::Span::ZERO)
    end
    expect_raises(IO::TimeoutError) do
      TestPort.new.read_fully(0, timeout: deadline.remaining)
    end
  end
end
