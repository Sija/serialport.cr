module SerialPort
  class PortConfig
    @ptr : LibSerialPort::PortConfig*

    def initialize
      SerialPort.check! LibSerialPort.new_config(out ptr)
      # libserialport 0.1.1 leaves this field uninitialized on allocation.
      begin
        SerialPort.check! LibSerialPort.set_config_xon_xoff(ptr, LibSerialPort::XonXoff::INVALID)
      rescue ex
        LibSerialPort.free_config(ptr)
        raise ex
      end
      @ptr = ptr
    end

    def dup : self
      self.class.new.tap do |copy|
        copy.baudrate = baudrate
        copy.bits = bits
        copy.parity = parity
        copy.stopbits = stopbits
        copy.rts = rts
        copy.cts = cts
        copy.dtr = dtr
        copy.dsr = dsr
        copy.xon_xoff = xon_xoff
      end
    end

    def to_unsafe
      raise ClosedError.new("Configuration has been finalized") if @ptr.null?
      @ptr
    end

    # :nodoc:
    def finalize
      return if @ptr.null?
      LibSerialPort.free_config(@ptr)
      @ptr = Pointer(LibSerialPort::PortConfig).null
    end

    def baudrate : Int32
      SerialPort.check! LibSerialPort.get_config_baudrate(self, out baudrate)
      baudrate
    end

    def baudrate=(baudrate : Int32) : Void
      SerialPort.check! LibSerialPort.set_config_baudrate(self, baudrate)
    end

    def parity : LibSerialPort::Parity
      SerialPort.check! LibSerialPort.get_config_parity(self, out parity)
      parity
    end

    def parity=(parity : LibSerialPort::Parity) : Void
      SerialPort.check! LibSerialPort.set_config_parity(self, parity)
    end

    def bits : Int32
      SerialPort.check! LibSerialPort.get_config_bits(self, out bits)
      bits
    end

    def bits=(bits : Int32) : Void
      SerialPort.check! LibSerialPort.set_config_bits(self, bits)
    end

    def stopbits : Int32
      SerialPort.check! LibSerialPort.get_config_stopbits(self, out stopbits)
      stopbits
    end

    def stopbits=(stopbits : Int32) : Void
      SerialPort.check! LibSerialPort.set_config_stopbits(self, stopbits)
    end

    def rts : LibSerialPort::RTS
      SerialPort.check! LibSerialPort.get_config_rts(self, out rts)
      rts
    end

    def rts=(rts : LibSerialPort::RTS) : Void
      SerialPort.check! LibSerialPort.set_config_rts(self, rts)
    end

    def cts : LibSerialPort::CTS
      SerialPort.check! LibSerialPort.get_config_cts(self, out cts)
      cts
    end

    def cts=(cts : LibSerialPort::CTS) : Void
      SerialPort.check! LibSerialPort.set_config_cts(self, cts)
    end

    def dtr : LibSerialPort::DTR
      SerialPort.check! LibSerialPort.get_config_dtr(self, out dtr)
      dtr
    end

    def dtr=(dtr : LibSerialPort::DTR) : Void
      SerialPort.check! LibSerialPort.set_config_dtr(self, dtr)
    end

    def dsr : LibSerialPort::DSR
      SerialPort.check! LibSerialPort.get_config_dsr(self, out dsr)
      dsr
    end

    def dsr=(dsr : LibSerialPort::DSR) : Void
      SerialPort.check! LibSerialPort.set_config_dsr(self, dsr)
    end

    def xon_xoff : LibSerialPort::XonXoff
      SerialPort.check! LibSerialPort.get_config_xon_xoff(self, out xon_xoff)
      xon_xoff
    end

    def xon_xoff=(xon_xoff : LibSerialPort::XonXoff) : Void
      SerialPort.check! LibSerialPort.set_config_xon_xoff(self, xon_xoff)
    end

    def flowcontrol=(flowcontrol : LibSerialPort::FlowControl) : Void
      SerialPort.check! LibSerialPort.set_config_flowcontrol(self, flowcontrol)
    end
  end
end
