module SerialPort
  class Port
    module Configuration
      # A fresh snapshot. Changes take effect only when explicitly saved.
      def config : PortConfig
        config = PortConfig.new
        SerialPort.check! LibSerialPort.get_config(self, config)
        config
      end

      def save(config : PortConfig) : Void
        SerialPort.check! LibSerialPort.set_config(self, config)
      end

      def configure(& : PortConfig ->) : Void
        edit_config(snapshot: true) { |settings| yield settings }
      end

      # Only explicitly assigned fields are applied. Unset fields have
      # libserialport's sentinel values, not the current port settings.
      def update_config(& : PortConfig ->) : Void
        edit_config(snapshot: false) { |changes| yield changes }
      end

      private def edit_config(*, snapshot : Bool, & : PortConfig ->) : Void
        check_open!
        generation = open_generation
        settings = snapshot ? config : PortConfig.new
        yield settings
        unless same_connection?(generation)
          raise ClosedError.new("Port connection changed while editing configuration")
        end
        save(settings)
      end

      def baudrate=(rate : LibC::Int)
        SerialPort.check! LibSerialPort.set_baudrate(self, rate)
      end

      def parity=(parity : LibSerialPort::Parity) : Void
        SerialPort.check! LibSerialPort.set_parity(self, parity)
      end

      def bits=(bits : LibC::Int)
        SerialPort.check! LibSerialPort.set_bits(self, bits)
      end

      def stopbits=(sb : LibC::Int)
        SerialPort.check! LibSerialPort.set_stopbits(self, sb)
      end

      def rts=(rts : LibSerialPort::RTS) : Void
        SerialPort.check! LibSerialPort.set_rts(self, rts)
      end

      def cts=(cts : LibSerialPort::CTS) : Void
        SerialPort.check! LibSerialPort.set_cts(self, cts)
      end

      def dtr=(dtr : LibSerialPort::DTR) : Void
        SerialPort.check! LibSerialPort.set_dtr(self, dtr)
      end

      def dsr=(dsr : LibSerialPort::DSR) : Void
        SerialPort.check! LibSerialPort.set_dsr(self, dsr)
      end

      def xon_xoff=(xx : LibSerialPort::XonXoff) : Void
        SerialPort.check! LibSerialPort.set_xon_xoff(self, xx)
      end

      def flowcontrol=(fc : LibSerialPort::FlowControl) : Void
        SerialPort.check! LibSerialPort.set_flowcontrol(self, fc)
      end
    end
  end
end
