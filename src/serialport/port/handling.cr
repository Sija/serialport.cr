module SerialPort
  class Port
    # Opens a port. The caller is responsible for closing it.
    def self.open(name : String, mode : Mode = :read_write) : self
      new(name).tap(&.open(mode))
    end

    # Returns the block result and closes the port even if the block raises.
    def self.open(name : String, mode : Mode = :read_write, &)
      port = open(name, mode)
      failed = false
      begin
        yield port
      rescue ex
        failed = true
        raise ex
      ensure
        begin
          port.close
        rescue error
          raise error unless failed
          log_close_failure(name, error)
        end
      end
    end

    private def self.log_close_failure(name : String, error : ::Exception) : Nil
      Log.warn(exception: error) { "Failed to close #{name} while handling another error" }
    rescue
      # Preserve the operation's exception even if the logging backend fails.
    end

    module Handling
      private enum State
        Closed
        Open
        CloseFailed
        Finalized
      end

      @state = State::Closed

      # :nodoc:
      getter open_generation = 0_u64

      # Whether this port currently owns an open connection.
      def open? : Bool
        @state.open?
      end

      # A retired port can never be reopened.
      def retired? : Bool
        @state.close_failed? || @state.finalized?
      end

      # :nodoc:
      def check_open! : Nil
        check_usable!
        raise ClosedError.new("Port is closed") if closed?
      end

      # :nodoc:
      def same_connection?(generation : UInt64) : Bool
        open? && open_generation == generation
      end

      private def check_usable!
        raise ClosedError.new("Port has been finalized") if @state.finalized?
        raise ClosedError.new("Close failed, create a new port") if @state.close_failed?
      end

      private def native_open(mode)
        LibSerialPort.open(@ptr, mode)
      end

      private def native_close
        LibSerialPort.close(@ptr)
      end

      # :nodoc:
      def finalize
        return if @state.finalized?
        was_open = open?
        @state = State::Finalized
        native_close if was_open
        LibSerialPort.free_port(@ptr) unless @ptr.null?
        @ptr = Pointer(LibSerialPort::Port).null
      end

      # True for unopened, closed and retired ports.
      def closed? : Bool
        !open?
      end

      # Opens the device synchronously. Returns `false` if already open.
      def open(mode : Mode = :read_write) : Bool
        if mode.none? || !Mode::All.includes?(mode)
          raise ::ArgumentError.new("Invalid port mode")
        end
        return false if open?
        check_usable!
        SerialPort.check! native_open(mode)
        @state = State::Open
        @open_generation &+= 1
        true
      end

      # Closes the connection synchronously. Returns `false` if already closed.
      def close : Bool
        return false if closed?
        # A failed close may have released the descriptor. Never retry it.
        @state = State::CloseFailed
        SerialPort.check! native_close
        @state = State::Closed
        true
      end
    end
  end
end
