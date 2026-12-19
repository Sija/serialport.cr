module SerialPort
  class Exception < ::Exception; end

  class ClosedError < Exception; end

  class ConfigurationConflictError < Exception; end

  class Error < Exception
    getter rc : LibSerialPort::Return

    def initialize(@rc : LibSerialPort::Return, message : String = "libserialport error #{rc.value}")
      super(message)
    end
  end

  class ArgumentError < Error
    def initialize
      super(LibSerialPort::Return::ERR_ARG, "Invalid argument to libserialport")
    end
  end

  class NotSupportedError < Error
    def initialize
      super(LibSerialPort::Return::ERR_SUPP, "Serial port operation is unsupported")
    end
  end

  class MemoryAllocationError < Error
    def initialize
      super(LibSerialPort::Return::ERR_MEM, "libserialport memory allocation failed")
    end
  end

  class OSError < Error
    getter code : Int32

    def initialize(message : String, @code : Int32)
      super(LibSerialPort::Return::ERR_FAIL, "#{message} (#{code})")
    end
  end
end
