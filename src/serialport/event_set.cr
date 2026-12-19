module SerialPort
  # A reusable set of events on open ports. Rebuild it after a port closes.
  class EventSet
    @ptr : LibSerialPort::EventSet*
    @ports = [] of Tuple(Port, UInt64)

    def self.open(&)
      set = new
      begin
        yield set
      ensure
        set.close
      end
    end

    def initialize
      SerialPort.check! LibSerialPort.new_event_set(out ptr)
      @ptr = ptr
    end

    def dup
      raise NotSupportedError.new
    end

    def closed? : Bool
      @ptr.null?
    end

    def close : Nil
      return if closed?
      LibSerialPort.free_event_set(@ptr)
      @ptr = Pointer(LibSerialPort::EventSet).null
      @ports.clear
    end

    def finalize
      close
    end

    # :nodoc:
    def self.validate_events!(events : LibSerialPort::Event) : Void
      if events.none? || !LibSerialPort::Event::All.includes?(events)
        raise ::ArgumentError.new("Invalid event selection")
      end
    end

    def add(port : Port, events : LibSerialPort::Event) : Void
      check_open!(port)
      EventSet.validate_events!(events)
      port.check_open!

      @ports << {port, port.open_generation}
      begin
        SerialPort.check! native_add(port, events)
      rescue ex
        # A failed registration can leave a partially modified native set.
        close
        raise ex
      end
    end

    # Both readiness and timeout return normally. Follow with nonblocking I/O.
    def wait(timeout : Time::Span = Time::Span::ZERO) : Void
      check_open!
      raise ::ArgumentError.new("Empty event set") if @ports.empty?
      SerialPort.check! LibSerialPort.wait(@ptr, Timeout.wait_milliseconds(timeout))
    end

    private def native_add(port, events)
      LibSerialPort.add_port_events(@ptr, port, events)
    end

    private def check_open!(candidate : Port? = nil)
      raise ClosedError.new("Event set is closed") if closed?
      duplicate = false
      @ports.each do |port, generation|
        unless port.same_connection?(generation)
          close
          raise ClosedError.new("A registered port was closed")
        end
        duplicate ||= port.same?(candidate) if candidate
      end
      raise ::ArgumentError.new("Combine event flags for the same port") if duplicate
    end
  end
end
