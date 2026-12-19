module SerialPort
  # A reusable set of events on open ports.
  #
  # Registrations retain their ports until the set closes. Closing or reopening
  # a registered port invalidates the set. Serialize access to the set and
  # coordinate port ownership for the duration of a wait.
  class EventSet
    private record Registration, port : Port, generation : UInt64

    @ptr : LibSerialPort::EventSet*
    @registrations = [] of Registration

    # Yields a new event set and closes it when the block exits.
    # Returns the block's result.
    def self.open(&)
      set = new
      begin
        yield set
      ensure
        set.close
      end
    end

    # Creates an empty set. Add at least one registration before waiting.
    def initialize
      SerialPort.check! LibSerialPort.new_event_set(out ptr)
      @ptr = ptr
    end

    # Event sets own native registrations and cannot be duplicated.
    def dup
      raise NotSupportedError.new
    end

    # Whether the set has released its native registrations.
    def closed? : Bool
      @ptr.null?
    end

    # Releases the registrations and their port references without closing ports.
    # Closing an already closed set has no effect.
    def close : Nil
      return if closed?
      LibSerialPort.free_event_set(@ptr)
      @ptr = Pointer(LibSerialPort::EventSet).null
      @registrations.clear
    end

    # Reports the registration count and closed state without accessing ports.
    def inspect(io : IO) : Nil
      io << "#<" << self.class << " registrations=" << @registrations.size << " closed=" << closed? << '>'
    end

    # :nodoc:
    def finalize
      close
    end

    # :nodoc:
    def self.validate_events!(events : LibSerialPort::Event) : Nil
      if events.none? || !LibSerialPort::Event::All.includes?(events)
        raise ::ArgumentError.new("Invalid event selection")
      end
    end

    # Registers an open port for one or more events. Combine flags in one
    # registration per port. A native registration failure closes the set.
    def add(port : Port, events : LibSerialPort::Event) : Nil
      validate_registrations!(port)
      EventSet.validate_events!(events)
      port.check_open!

      @registrations << Registration.new(port, port.open_generation)
      begin
        SerialPort.check! native_add(port, events)
      rescue ex
        # A failed registration can leave a partially modified native set.
        close
        raise ex
      end
    end

    # Blocks the calling thread until readiness or timeout (zero is indefinite).
    # Both return normally. Follow with nonblocking I/O.
    # A stale registration closes the set and raises `ClosedError`.
    def wait(timeout : Time::Span = Time::Span::ZERO) : Nil
      validate_registrations!
      raise ::ArgumentError.new("Empty event set") if @registrations.empty?
      SerialPort.check! LibSerialPort.wait(@ptr, Timeout.wait_milliseconds(timeout))
    end

    private def native_add(port, events)
      LibSerialPort.add_port_events(@ptr, port, events)
    end

    private def validate_registrations!(candidate : Port? = nil) : Nil
      raise ClosedError.new("Event set is closed") if closed?
      duplicate = false
      @registrations.each do |registration|
        unless registration.port.same_connection?(registration.generation)
          close
          raise ClosedError.new("A registered port was closed")
        end
        duplicate ||= registration.port.same?(candidate) if candidate
      end
      raise ::ArgumentError.new("Combine event flags for the same port") if duplicate
    end
  end
end
