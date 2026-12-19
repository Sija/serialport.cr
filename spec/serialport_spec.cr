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

describe SerialPort::PortConfig do
  it "initializes every unset field even across native allocation reuse" do
    64.times do
      config = SerialPort::PortConfig.new
      config.baudrate.should eq(-1)
      config.bits.should eq(-1)
      config.stopbits.should eq(-1)
      {% for field in %w[parity rts cts dtr dsr xon_xoff] %}
        config.{{ field.id }}.value.should eq(-1)
      {% end %}
      config.xon_xoff = :inout
    end
    GC.collect
    SerialPort::PortConfig.new.xon_xoff.value.should eq(-1)
  end

  it "retires a finalized configuration exactly once" do
    config = SerialPort::PortConfig.new
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.to_unsafe }
    expect_raises(SerialPort::ClosedError) { config.baudrate }
    config.finalize
  end

  it "duplicates all settings without sharing the allocation" do
    original = SerialPort::PortConfig.new
    original.baudrate = 9600
    original.bits = 8
    original.parity = :odd
    original.stopbits = 2
    original.flowcontrol = :rtscts
    original.dtr = :on
    original.dsr = :ignore
    original.xon_xoff = :inout
    copy = original.dup
    copy.to_unsafe.should_not eq(original.to_unsafe)
    {% for field in %w[baudrate bits parity stopbits rts cts dtr dsr xon_xoff] %}
      copy.{{ field.id }}.should eq(original.{{ field.id }})
    {% end %}
    copy.baudrate = 115200
    original.baudrate.should eq(9600)
    SerialPort::PortConfig.new.dup.baudrate.should eq(-1)
  end

  it "disables existing hardware flow control when the snapshot has the line state" do
    config = SerialPort::PortConfig.new
    config.flowcontrol = :rtscts
    config.flowcontrol = :none
    config.rts.should eq(LibSerialPort::RTS::ON)
    config.cts.should eq(LibSerialPort::CTS::IGNORE)

    config.flowcontrol = :dtrdsr
    config.flowcontrol = :none
    config.dtr.should eq(LibSerialPort::DTR::ON)
    config.dsr.should eq(LibSerialPort::DSR::IGNORE)

    partial = SerialPort::PortConfig.new
    partial.flowcontrol = :none
    partial.rts.should eq(LibSerialPort::RTS::INVALID)
    partial.dtr.should eq(LibSerialPort::DTR::INVALID)
  end

  it "round trips settings and accepts symbol literals and enums" do
    config = SerialPort::PortConfig.new
    [9600, 115200, 230400].each do |rate|
      config.baudrate = rate
      config.baudrate.should eq(rate)
    end
    config.bits = 8
    config.bits.should eq(8)
    config.stopbits = 1
    config.stopbits.should eq(1)
    config.parity = :even
    config.parity.should eq(LibSerialPort::Parity::EVEN)
    config.parity = LibSerialPort::Parity::ODD
    config.parity.should eq(LibSerialPort::Parity::ODD)
    config.flowcontrol = :rtscts
    config.rts.should eq(LibSerialPort::RTS::FLOWCONTROL)
    config.cts.should eq(LibSerialPort::CTS::FLOWCONTROL)
  end
end
