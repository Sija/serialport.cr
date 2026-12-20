require "log"
require "./serialport/lib/*"
require "./serialport/*"

module SerialPort
  Log = ::Log.for("serialport")

  # The version reported by the linked library, independent of the shard version.
  # The upstream 0.1.2 header still reports 0.1.1; do not use this for feature detection.
  def self.lib_version : String
    String.new LibSerialPort.get_package_version_string
  end

  protected def self.validate_flags!(flags : T, message : String) : Nil forall T
    raise ::ArgumentError.new(message) if flags.none? || !T.valid?(flags)
  end

  # :nodoc:
  def self.check!(count : Int32) : Int32
    check!(ReturnCode.new(count)) if count.negative?
    count
  end

  # :nodoc:
  def self.check!(rc : ReturnCode) : Nil
    raise NativeError.from_return_code(rc) unless rc.ok?
  end
end
