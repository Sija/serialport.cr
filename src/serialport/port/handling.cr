module SerialPort
  class Port
    def self.open(name : String, mode : LibSerialPort::Mode = :read_write, &)
      port = new(name)
      port.open(mode)
      failed = false
      begin
        yield port
      rescue ex
        failed = true
        raise ex
      ensure
        begin
          port.close
        rescue close_error
          raise close_error unless failed
          log_close_failure(name, close_error)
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

      def opened? : Bool
        @state.open?
      end

      # A retired port can never be reopened.
      def retired? : Bool
        @state.close_failed? || @state.finalized?
      end

      # :nodoc:
      def check_open! : Nil
        check_usable!
        raise ArgumentError.new if closed?
      end

      # :nodoc:
      def same_connection?(generation : UInt64) : Bool
        opened? && open_generation == generation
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
        was_open = opened?
        @state = State::Finalized
        native_close if was_open
        LibSerialPort.free_port(@ptr) unless @ptr.null?
        @ptr = Pointer(LibSerialPort::Port).null
      end

      def closed?
        !opened?
      end

      def open(mode : LibSerialPort::Mode) : Bool
        if mode.none? || !LibSerialPort::Mode::All.includes?(mode)
          raise ::ArgumentError.new("Invalid port mode")
        end
        return false if opened?
        check_usable!
        SerialPort.check! native_open(mode)
        @state = State::Open
        @open_generation &+= 1
        true
      end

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
