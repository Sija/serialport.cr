require "spec"
require "../src/serialport"

# Exercise the real lifecycle without opening a device.
class TestPort < SerialPort::Port
  def initialize
    @ptr = Pointer(LibSerialPort::Port).null
  end

  private def native_open(mode)
    SerialPort::ReturnCode::Ok
  end

  private def native_close
    SerialPort::ReturnCode::Ok
  end
end

# Simulate a device that disconnects before the block closes its handle.
class DisconnectedPort < TestPort
  getter close_attempts = 0

  def initialize(name : String)
    super()
  end

  private def native_close
    @close_attempts += 1
    raise SerialPort::OSError.new("Disconnected", 5)
  end
end
