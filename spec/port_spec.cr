require "./spec_helper"

# Exercise the configuration block with real native snapshots and no device.
private class ConfigurationRecorder
  include SerialPort::Port::Configuration

  getter saved : SerialPort::PortConfig?

  def config : SerialPort::PortConfig
    SerialPort::PortConfig.new
  end

  def save(config : SerialPort::PortConfig) : Void
    @saved = config
  end
end

describe SerialPort::Port::Configuration do
  it "applies a fresh snapshot only on normal block completion" do
    recorder = ConfigurationRecorder.new
    recorder.configure { |config| config.baudrate = 115200 }
    expect_raises(Exception, "cancel") do
      recorder.configure do |config|
        config.baudrate = 9600
        raise "cancel"
      end
    end
    recorder.saved.not_nil!.baudrate.should eq(115200)
  end
end
