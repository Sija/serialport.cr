require "./spec_helper"

VERSION_PATTERN = /^\d+(\.\d+){2,3}(-\w+)?$/

describe SerialPort do
  describe "VERSION" do
    it "should have proper format" do
      SerialPort::VERSION.should match VERSION_PATTERN
    end
  end

  describe ".lib_version" do
    it "should have proper format" do
      SerialPort.lib_version.should match VERSION_PATTERN
    end
  end

  it "groups port state and native errors under one base type" do
    SerialPort::ClosedError.new.should be_a(SerialPort::Error)
    SerialPort::ConfigurationConflictError.new.should be_a(SerialPort::Error)
    SerialPort::InvalidArgumentError.new.should be_a(SerialPort::Error)
  end

  it "accepts success and preserves native error codes" do
    SerialPort.check!(SerialPort::ReturnCode::Ok)
    rc = SerialPort::ReturnCode::ErrArg
    error = expect_raises(SerialPort::InvalidArgumentError) { SerialPort.check!(rc) }
    error.return_code.should eq(rc)
  end

  it "provides exception messages alongside structured error codes" do
    error = SerialPort::OSError.new("Device disconnected", 5)
    error.message.should eq("Device disconnected (5)")
    error.os_error_code.should eq(5)
    error.return_code.should eq(SerialPort::ReturnCode::ErrFail)
    [-1, -3, -4, -99].each do |code|
      failure = expect_raises(SerialPort::NativeError) { SerialPort.check!(code) }
      failure.message.should eq(failure.to_s)
      failure.message.should_not be_nil
    end
  end

  it "distinguishes counts from error codes" do
    SerialPort.check!(123).should eq(123)
    expect_raises(SerialPort::MemoryAllocationError) { SerialPort.check!(-3) }
    expect_raises(SerialPort::NotSupportedError) { SerialPort.check!(-4) }
    error = expect_raises(SerialPort::NativeError) { SerialPort.check!(-99) }
    error.return_code.value.should eq(-99)
  end
end
