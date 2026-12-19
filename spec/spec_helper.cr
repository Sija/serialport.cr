require "spec"
require "../src/serialport"

# Exercise the real lifecycle without opening a device.
class TestPort < SerialPort::Port
  def initialize
    @ptr = Pointer(LibSerialPort::Port).null
  end

  private def native_open(mode)
    LibSerialPort::Return::OK
  end

  private def native_close
    LibSerialPort::Return::OK
  end
end
