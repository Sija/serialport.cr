require "log"
require "./serialport/lib/*"
require "./serialport/*"

module SerialPort
  Log = ::Log.for("serialport")

  def self.package_version : String
    String.new LibSerialPort.get_package_version_string
  end

  def self.check!(rc : LibSerialPort::Return) : Void
    Log.debug { "libserialport returned #{rc}" }
    return if rc.ok?

    case rc
    when .err_arg?
      raise ArgumentError.new
    when .err_fail?
      code = LibSerialPort.last_error_code.to_i
      message_ptr = LibSerialPort.last_error_message
      message = String.new message_ptr
      LibSerialPort.free_error_message message_ptr
      raise OSError.new(message, code)
    when .err_supp?
      raise NotSupportedError.new
    when .err_mem?
      raise MemoryAllocationError.new
    end
  end
end
