module SerialPort
  class Port
    private enum BreakState
      Inactive
      Manual
      Scoped
    end

    @break_state = BreakState::Inactive

    # Queries the input signal lines on the open port.
    def signals : Signal
      check_open!
      SerialPort.check! LibSerialPort.get_signals(self, out signal_mask)
      signal_mask
    end

    # Whether a break is active on the current open connection according to
    # the wrapper's tracked state, without querying the device.
    def break_active? : Bool
      open? && !@break_state.inactive?
    end

    # Starts a break condition. Use `end_break` to release it.
    # Cannot be used while a scoped break owns the connection.
    def start_break : Nil
      check_open!
      check_break_scope!
      activate_break(:manual)
    end

    # Ends a break condition on the open port.
    # Cannot be used while a scoped break owns the connection.
    def end_break : Nil
      check_open!
      check_break_scope!

      generation = open_generation
      SerialPort.check! native_end_break
      check_connection!(generation, "ending break")

      @break_state = BreakState::Inactive
    end

    # Asserts a break, yields `self` and returns the block's result.
    # Releases only the original connection's break, even if the block raises.
    def with_break(&)
      check_open!

      unless @break_state.inactive?
        raise InvalidStateError.new("A break is already active")
      end

      generation = activate_break(:scoped)
      cleanup = -> do
        # Release scoped ownership first so a failed native end can be retried.
        @break_state = BreakState::Manual
        end_break
      end
      with_connection_cleanup(generation, "end break on", cleanup) { yield self }
    end

    # Asserts a break for a positive duration, then releases it.
    # The caller must serialize access to the port while sleeping.
    def send_break(duration : Time::Span) : Nil
      raise ::ArgumentError.new("Break duration must be positive") unless duration.positive?
      with_break { sleep duration }
    end

    private def check_break_scope! : Nil
      if @break_state.scoped?
        raise InvalidStateError.new("A scoped break is active")
      end
    end

    private def activate_break(state : BreakState) : UInt64
      generation = open_generation

      SerialPort.check! native_start_break
      check_connection!(generation, "starting break")
      @break_state = state

      generation
    end

    private def native_start_break
      LibSerialPort.start_break(self)
    end

    private def native_end_break
      LibSerialPort.end_break(self)
    end
  end
end
