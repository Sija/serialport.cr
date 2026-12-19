require "log"
require "./serialport/lib/*"
require "./serialport/*"

module SerialPort
  Log = ::Log.for("serialport")

  def self.package_version : String
    String.new LibSerialPort.get_package_version_string
  end

  def self.check_count!(count : Int32) : Int32
    check!(LibSerialPort::Return.new(count)) if count < 0
    count
  end

  def self.check!(rc : LibSerialPort::Return) : Void
    if rc.err_fail?
      code = LibSerialPort.last_error_code
      ptr = LibSerialPort.last_error_message
      raise OSError.new("Unknown OS error", code) if ptr.null?
      begin
        raise OSError.new(String.new(ptr), code)
      ensure
        LibSerialPort.free_error_message(ptr)
      end
    end

    Log.debug { "libserialport returned #{rc}" }
    case rc
    when .ok?
      return
    when .err_arg?
      raise ArgumentError.new
    when .err_supp?
      raise NotSupportedError.new
    when .err_mem?
      raise MemoryAllocationError.new
    else
      raise Error.new(rc)
    end
  end
end
