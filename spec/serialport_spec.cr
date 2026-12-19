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
end
