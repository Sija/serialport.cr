require "./spec_helper"

VERSION_PATTERN = /^\d+(\.\d+){2,3}(-\w+)?$/

describe SerialPort do
  describe "VERSION" do
    it "should have proper format" do
      SerialPort::VERSION.should match VERSION_PATTERN
    end
  end

  describe ".package_version" do
    it "should have proper format" do
      SerialPort.package_version.should match VERSION_PATTERN
    end
  end

  it "accepts success and preserves native error codes" do
    SerialPort.check!(LibSerialPort::Return::OK)
    rc = LibSerialPort::Return::ERR_ARG
    error = expect_raises(SerialPort::ArgumentError) { SerialPort.check!(rc) }
    error.rc.should eq(rc)
  end

  it "provides exception messages alongside structured error codes" do
    error = SerialPort::OSError.new("Device disconnected", 5)
    error.message.should eq("Device disconnected (5)")
    error.code.should eq(5)
    error.rc.should eq(LibSerialPort::Return::ERR_FAIL)
    [-1, -3, -4, -99].each do |code|
      failure = expect_raises(SerialPort::Error) { SerialPort.check_count!(code) }
      failure.message.should eq(failure.to_s)
      failure.message.should_not be_nil
    end
  end

  it "distinguishes counts from error codes" do
    SerialPort.check_count!(123).should eq(123)
    expect_raises(SerialPort::MemoryAllocationError) { SerialPort.check_count!(-3) }
    expect_raises(SerialPort::NotSupportedError) { SerialPort.check_count!(-4) }
    error = expect_raises(SerialPort::Error) { SerialPort.check_count!(-99) }
    error.rc.value.should eq(-99)
  end
end

describe SerialPort::Port::Config do
  it "initializes every unset field even across native allocation reuse" do
    64.times do
      config = SerialPort::Port::Config.new
      config.baud_rate.should eq(-1)
      config.data_bits.should eq(-1)
      config.stop_bits.should eq(-1)
      {% for field in %w[parity rts cts dtr dsr xon_xoff] %}
        config.{{ field.id }}.value.should eq(-1)
      {% end %}
      config.xon_xoff = :in_out
    end
    GC.collect
    SerialPort::Port::Config.new.xon_xoff.value.should eq(-1)
  end

  it "retires a finalized configuration exactly once" do
    config = SerialPort::Port::Config.new
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.to_unsafe }
    expect_raises(SerialPort::ClosedError) { config.baud_rate }
    config.finalize
  end

  it "duplicates all settings without sharing the allocation" do
    original = SerialPort::Port::Config.new
    original.baud_rate = 9600
    original.data_bits = 8
    original.parity = :odd
    original.stop_bits = 2
    original.flow_control = :rts_cts
    original.dtr = :on
    original.dsr = :ignore
    original.xon_xoff = :in_out
    copy = original.dup
    copy.to_unsafe.should_not eq(original.to_unsafe)
    {% for field in %w[baud_rate data_bits parity stop_bits rts cts dtr dsr xon_xoff] %}
      copy.{{ field.id }}.should eq(original.{{ field.id }})
    {% end %}
    copy.baud_rate = 115200
    original.baud_rate.should eq(9600)
    SerialPort::Port::Config.new.dup.baud_rate.should eq(-1)
  end

  it "disables existing hardware flow control when the snapshot has the line state" do
    config = SerialPort::Port::Config.new
    config.flow_control = :rts_cts
    config.flow_control = :none
    config.rts.should eq(SerialPort::RTS::On)
    config.cts.should eq(SerialPort::CTS::Ignore)

    config.flow_control = :dtr_dsr
    config.flow_control = :none
    config.dtr.should eq(SerialPort::DTR::On)
    config.dsr.should eq(SerialPort::DSR::Ignore)

    partial = SerialPort::Port::Config.new
    partial.flow_control = :none
    partial.rts.should eq(SerialPort::RTS::Invalid)
    partial.dtr.should eq(SerialPort::DTR::Invalid)
  end

  it "round trips settings and accepts symbol literals and enums" do
    config = SerialPort::Port::Config.new
    [9600, 115200, 230400].each do |rate|
      config.baud_rate = rate
      config.baud_rate.should eq(rate)
    end
    config.data_bits = 8
    config.data_bits.should eq(8)
    config.stop_bits = 1
    config.stop_bits.should eq(1)
    config.parity = :even
    config.parity.should eq(SerialPort::Parity::Even)
    config.parity = SerialPort::Parity::Odd
    config.parity.should eq(SerialPort::Parity::Odd)
    config.flow_control = :rts_cts
    config.rts.should eq(SerialPort::RTS::FlowControl)
    config.cts.should eq(SerialPort::CTS::FlowControl)
  end
end
