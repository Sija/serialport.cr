require "log"
require "./serialport/lib/*"
require "./serialport/*"

module SerialPort
  Log = ::Log.for("serialport")

  # The linked libserialport package version, independent of the shard version.
  def self.lib_version : String
    String.new LibSerialPort.get_package_version_string
  end

  # :nodoc:
  def self.validate_flags!(flags : T, message : String) : Nil forall T
    raise ::ArgumentError.new(message) if flags.none? || !T.valid?(flags)
  end

  # :nodoc:
  def self.check_count!(count : Int32) : Int32
    check!(ReturnCode.new(count)) if count < 0
    count
  end

  # :nodoc:
  def self.check!(rc : ReturnCode) : Nil
    return if rc.ok?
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

    case rc
    when .err_arg?
      raise InvalidArgumentError.new
    when .err_supp?
      raise NotSupportedError.new
    when .err_mem?
      raise MemoryAllocationError.new
    else
      raise NativeError.new(rc)
    end
  end
end
