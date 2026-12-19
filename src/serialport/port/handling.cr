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
          begin
            Log.warn(exception: close_error) { "Failed to close #{name} while handling another error" }
          rescue
            # A failing log backend must not replace the operation's exception.
          end
        end
      end
    end

    module Handling
      private enum State
        Closed
        Open
        CloseFailed
      end

      @state = State::Closed

      # :nodoc:
      getter open_generation = 0_u64

      def opened? : Bool
        @state.open?
      end

      private def check_usable!
        raise ClosedError.new("Close failed, create a new port") if @state.close_failed?
      end

      private def native_open(mode)
        LibSerialPort.open(@ptr, mode)
      end

      private def native_close
        LibSerialPort.close(@ptr)
      end

      def finalize
        # Finalizers must not raise. Explicit close reports errors.
        native_close if opened?
        LibSerialPort.free_port(@ptr) unless @ptr.null?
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
