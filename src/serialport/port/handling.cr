module SerialPort
  class Port
    # Opens a port by device name or path. The caller is responsible for closing it.
    def self.open(name : String | Path, mode : Mode = :read_write) : self
      validate_mode!(mode)

      new(name.to_s)
        .tap(&.open(mode))
    end

    # Yields a newly opened instance of the receiving class and returns the
    # block's result. Closes the original connection even if the block raises.
    def self.open(name : String | Path, mode : Mode = :read_write, &)
      validate_mode!(mode)

      name = name.to_s
      new(name).with_open(mode, name) do |port|
        yield port
      end
    end

    protected def self.validate_mode!(mode : Mode) : Nil
      SerialPort.validate_flags!(mode, "Invalid port mode")
    end

    private enum State
      Closed
      Open
      CloseFailed
      Finalized
    end

    @state = State::Closed

    # Access mode of the current open connection, or nil when closed or retired.
    getter mode : Mode?

    # Whether the current connection permits reading, not whether data is ready.
    def readable? : Bool
      mode.try(&.read?) || false
    end

    # Whether the current connection permits writing, not whether space is available.
    def writable? : Bool
      mode.try(&.write?) || false
    end

    # Identifies the current connection, unique across all ports in the
    # process, so a kept poller can recognize a connection without holding
    # its port. Zero until the first open. Atomic, so a thread checking the
    # connection never sees a half-written value where 64-bit stores are
    # not single instructions; the fences around `@state` order it.
    @open_generation = Atomic(UInt64).new(0_u64)

    protected def open_generation : UInt64
      @open_generation.get(:relaxed)
    end

    # The last generation handed out by `open`, across all ports.
    @@last_generation = Atomic(UInt64).new(0_u64)

    # Whether this port currently owns an open connection.
    def open? : Bool
      @state.open?
    end

    # Whether this port is closed and can be opened again.
    def reopenable? : Bool
      @state.closed?
    end

    # A retired port can never be reopened.
    def retired? : Bool
      @state.close_failed? || @state.finalized?
    end

    protected def check_open! : Nil
      check_usable!
      raise ClosedError.new("Port is closed") if closed?
    end

    private def check_readable! : Nil
      check_access!(read: true)
    end

    private def check_writable! : Nil
      check_access!(write: true)
    end

    protected def check_event_access!(events : Event) : Nil
      check_access!(read: events.rx_ready?, write: events.tx_ready?)
    end

    # A port closed by another thread between the state and mode checks
    # raises `ClosedError`, not a mode error: `close` publishes the state
    # before clearing the mode, and `open` the mode before the state.
    private def check_access!(*, read : Bool = false, write : Bool = false) : Nil
      check_open!
      Atomic.fence(:acquire)
      current = mode
      return if (!read || current.try(&.read?)) && (!write || current.try(&.write?))

      Atomic.fence(:acquire)
      check_open!
      raise InvalidStateError.new("Port is not readable") if read && !current.try(&.read?)
      raise InvalidStateError.new("Port is not writable")
    end

    # Always called on `Port` itself, so subclasses share one sequence.
    protected def self.next_generation : UInt64
      @@last_generation.add(1, :relaxed) &+ 1
    end

    # Reads the state before the generation, which `open` publishes first, so
    # another thread reopening the port cannot pair the new state with the
    # previous generation.
    protected def same_connection?(generation : UInt64) : Bool
      return false unless open?

      Atomic.fence(:acquire)
      open_generation == generation
    end

    private def check_connection!(generation : UInt64, operation : String) : Nil
      unless same_connection?(generation)
        raise ClosedError.new("Port connection changed while #{operation}")
      end
    end

    # The caller has checked access. Discard a callback's result if it closed
    # or replaced the connection, but preserve exceptions from the callback.
    private def on_same_connection(operation : String, &)
      generation = open_generation
      result = yield
      check_connection!(generation, operation)
      result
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
      Atomic.fence(:release)
      @mode = nil

      native_close if was_open
      LibSerialPort.free_port(@ptr) unless @ptr.null?
      @ptr = Pointer(LibSerialPort::Port).null
    end

    # True for unopened, closed and retired ports.
    def closed? : Bool
      !open?
    end

    # Opens the device synchronously. Returns `false` if already open,
    # leaving the current mode unchanged even if *mode* differs.
    def open(mode : Mode = :read_write) : Bool
      Port.validate_mode!(mode)
      return false if open?

      check_usable!
      SerialPort.check! native_open(mode)
      @mode = mode
      @break_state = BreakState::Inactive
      @open_generation.set(Port.next_generation, :relaxed)
      # Publish the connection before the state (see `check_access!`).
      Atomic.fence(:release)
      @state = State::Open

      true
    end

    # Opens a new connection, yields `self` and returns the block's result.
    # An already-open port is rejected. Cleanup only closes this connection.
    def open(mode : Mode = :read_write, &)
      with_open(mode, nil) { |port| yield port }
    end

    protected def with_open(mode : Mode, label : String?, &)
      raise InvalidStateError.new("Port is already open") unless open(mode)

      with_connection_cleanup(open_generation, "close", -> { close; nil }, label) do
        yield self
      end
    end

    private def with_connection_cleanup(generation : UInt64, action : String, cleanup : ->, label : String? = nil, &)
      failed = false
      begin
        yield
      rescue ex
        failed = true
        raise ex
      ensure
        begin
          cleanup.call if same_connection?(generation)
        rescue error
          raise error unless failed
          log_cleanup_failure(action, label, error)
        end
      end
    end

    private def log_cleanup_failure(action : String, label : String?, error : ::Exception) : Nil
      Log.warn(exception: error) do
        "Failed to #{action} #{label || inspect} while handling another error"
      end
    rescue
      # Preserve the operation's exception even if the logging backend fails.
    end

    # Closes the connection synchronously. Returns `false` if already closed.
    #
    # On POSIX, fibers waiting on this port wake and raise `ClosedError` (or
    # return their progress). Closing from another thread can race with a
    # native call in progress on the descriptor: stop such I/O first.
    def close : Bool
      return false if closed?

      # A failed close may have released the descriptor. Never retry it.
      @state = State::CloseFailed
      # Publish the state before clearing the mode (see `check_access!`).
      Atomic.fence(:release)
      @mode = nil

      {% if flag?(:unix) %}
        # Wake fibers waiting on this connection; they observe the change.
        # After the state change, so waits registering later skip waiting.
        Readiness.cancel(self)
      {% end %}

      SerialPort.check! native_close
      @state = State::Closed

      true
    end
  end
end
