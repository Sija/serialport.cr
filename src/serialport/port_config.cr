module SerialPort
  class PortConfig
    @ptr : LibSerialPort::PortConfig*

    def initialize
      SerialPort.check! LibSerialPort.new_config(out ptr)
      @ptr = ptr
    end

    def to_unsafe
      @ptr
    end

    def finalize
      LibSerialPort.free_config(@ptr)
    end

    def baudrate : Int32
      SerialPort.check! LibSerialPort.get_config_baud_rate(self, out baudrate)
      baudrate.to_i
    end

    def baudrate=(baudrate : Int32) : Nil
      SerialPort.check! LibSerialPort.set_config_baud_rate(self, baudrate)
    end

    def parity : LibSerialPort::Parity
      SerialPort.check! LibSerialPort.get_config_parity(self, out parity)
      parity
    end

    def parity=(parity : Symbol) : Nil
      parity = LibSerialPort::Parity.parse(parity.to_s)
      SerialPort.check! LibSerialPort.set_config_parity(self, parity)
    end

    def bits : Int32
      SerialPort.check! LibSerialPort.get_config_data_bits(self, out bits)
      bits.to_i
    end

    def bits=(bits : Int32) : Nil
      SerialPort.check! LibSerialPort.set_config_data_bits(self, bits)
    end

    def stopbits : Int32
      SerialPort.check! LibSerialPort.get_config_stop_bits(self, out stopbits)
      stopbits.to_i
    end

    def stopbits=(stopbits : Int32) : Nil
      SerialPort.check! LibSerialPort.set_config_stop_bits(self, stopbits)
    end

    def rts : LibSerialPort::RTS
      SerialPort.check! LibSerialPort.get_config_rts(self, out rts)
      rts
    end

    def rts=(rts : Symbol) : Nil
      rts = LibSerialPort::RTS.parse(rts.to_s)
      SerialPort.check! LibSerialPort.set_config_rts(self, rts)
    end

    def cts : LibSerialPort::CTS
      SerialPort.check! LibSerialPort.get_config_cts(self, out cts)
      cts
    end

    def cts=(cts : Symbol) : Nil
      cts = LibSerialPort::CTS.parse(cts.to_s)
      SerialPort.check! LibSerialPort.set_config_cts(self, cts)
    end

    def dtr : LibSerialPort::DTR
      SerialPort.check! LibSerialPort.get_config_dtr(self, out dtr)
      dtr
    end

    def dtr=(dtr : Symbol) : Nil
      dtr = LibSerialPort::DTR.parse(dtr.to_s)
      SerialPort.check! LibSerialPort.set_config_dtr(self, dtr)
    end

    def dsr : LibSerialPort::DSR
      SerialPort.check! LibSerialPort.get_config_dsr(self, out dsr)
      dsr
    end

    def dsr=(dsr : Symbol) : Nil
      dsr = LibSerialPort::DSR.parse(dsr.to_s)
      SerialPort.check! LibSerialPort.set_config_dsr(self, dsr)
    end

    def xon_xoff : LibSerialPort::XonXoff
      SerialPort.check! LibSerialPort.get_config_xon_xoff(self, out xon_xoff)
      xon_xoff
    end

    def xon_xoff=(xon_xoff : Symbol) : Nil
      xon_xoff = LibSerialPort::XonXoff.parse(xon_xoff.to_s)
      SerialPort.check! LibSerialPort.set_config_xon_xoff(self, xon_xoff)
    end

    def flowcontrol=(flowcontrol : Symbol) : Nil
      flowcontrol = LibSerialPort::FlowControl.parse(flowcontrol.to_s)
      SerialPort.check! LibSerialPort.set_config_flow_control(self, flowcontrol)
    end
  end
end
