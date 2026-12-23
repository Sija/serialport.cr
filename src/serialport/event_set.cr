require "./readiness"

module SerialPort
  # A reusable set of events on open ports.
  #
  # Registrations retain their ports until the set closes. Closing or reopening
  # a registered port invalidates the set. Serialize access to the set and
  # coordinate port ownership for the duration of a wait.
  #
  # Registration queries (`size`, `empty?`, `includes?`, `events_for`, `[]`,
  # `[]?`, `fetch`, `ports` and `to_h`) take O(n) time: any stale connection
  # closes the set and raises `ClosedError`. Prefer `each_registration` to
  # repeated lookups for all ports.
  class EventSet
    private record Registration, port : Port, generation : UInt64, events : Event do
      def current? : Bool
        port.same_connection?(generation)
      end

      def matches?(candidate : Port) : Bool
        port.same?(candidate)
      end

      delegate includes?, to: @events
    end

    {% if flag?(:unix) %}
      # The owner of each descriptor, by index, so closing a registered port
      # can cancel a pending wait.
      private struct Owners
        include Indexable(Readiness::Owner)

        def initialize(@registrations : Array(Registration))
        end

        def size : Int32
          @registrations.size
        end

        def unsafe_fetch(index : Int) : Readiness::Owner
          registration = @registrations.unsafe_fetch(index)
          Readiness::Owner.new(registration.port, registration.generation)
        end
      end
    {% end %}

    {% if flag?(:unix) %}
      @descriptors = [] of LibPoll::Descriptor
      @closed = true
      # The poller reused by this set's waits.
      @readiness_slot = Readiness::Slot.new
    {% else %}
      @ptr = Pointer(LibSerialPort::EventSet).null
    {% end %}

    @registrations = [] of Registration
    @busy = false

    # Yields a new instance of the receiving class and returns the block's
    # result. Closes the set on normal return, early exit or exception.
    def self.open(&)
      set = new
      begin
        yield set
      ensure
        set.close
      end
    end

    # Registers *port* before yielding. Closes the set even if registration
    # fails. Never closes the port. Returns the block's result.
    def self.open(port : Port, events : Event, &)
      open do |set|
        set.add(port, events)
        yield set
      end
    end

    # Creates an empty set. Add at least one registration before waiting.
    def initialize
      {% if flag?(:unix) %}
        @closed = false
      {% else %}
        SerialPort.check! LibSerialPort.new_event_set(out ptr)
        @ptr = ptr
      {% end %}
    end

    # Event sets own native registrations and cannot be duplicated.
    def dup
      raise UnsupportedOperationError.new("Event sets cannot be duplicated")
    end

    # Whether the set has released its native registrations.
    def closed? : Bool
      {% if flag?(:unix) %}
        @closed
      {% else %}
        @ptr.null?
      {% end %}
    end

    # Number of registered ports. A closed set is empty. A stale registration
    # closes the entire set and raises `ClosedError`.
    def size : Int32
      return 0 if closed?
      validate_registrations!
      @registrations.size
    end

    # Whether there are no registered ports. Closed sets are empty.
    def empty? : Bool
      size.zero?
    end

    # Whether this exact port object is registered. A stale registration
    # anywhere in the set closes the set and raises `ClosedError`.
    def includes?(port : Port) : Bool
      !self[port]?.nil?
    end

    # Whether this port is registered for all of *events*, not whether it is ready.
    # An absent port or a closed set returns false; stale registrations raise.
    def includes?(port : Port, events : Event) : Bool
      SerialPort.validate_flags!(events, "Invalid event selection")
      fetch(port, :none).includes?(events)
    end

    # The registered event mask for this exact port object, or `nil` if it is
    # absent or the set is closed. A stale registration closes the entire set
    # and raises `ClosedError`.
    def events_for(port : Port) : Event?
      self[port]?
    end

    # Returns the registered event mask, or `nil` for an absent port or
    # closed set. A stale registration closes the set and raises `ClosedError`.
    def []?(port : Port) : Event?
      return if closed?
      find_registration?(port).try(&.events)
    end

    # Returns the registered event mask, or raises `KeyError` for an absent
    # port or closed set. A stale registration raises `ClosedError` instead.
    def [](port : Port) : Event
      fetch(port) { raise KeyError.new("Port is not registered") }
    end

    # Returns the registered event mask, or *default* if the port is absent
    # or the set is closed. A stale registration raises `ClosedError` instead.
    def fetch(port : Port, default : Event) : Event
      self[port]? || default
    end

    # Like `[]?`, with an explicit nil default.
    def fetch(port : Port, default : Nil) : Event?
      self[port]?
    end

    # Returns the registered mask or an arbitrary eager fallback. A named
    # fallback keeps positional event literals such as `:none` auto-cast to `Event`.
    # Stale registrations still raise `ClosedError`.
    def fetch(port : Port, *, fallback)
      self[port]? || fallback
    end

    # Returns the registered event mask, or yields *port* to the fallback block
    # if it is absent or the set is closed. A stale registration raises
    # `ClosedError` without invoking the block.
    def fetch(port : Port, &)
      self[port]? || yield port
    end

    # Yields registered ports and their masks in insertion order, not
    # readiness results. Closed sets yield nothing. New registrations added
    # by the block are not visited; closing the set stops iteration.
    # Do not close or reopen registered ports while iterating.
    def each_registration(& : Port, Event ->) : Nil
      return if closed? || @registrations.empty?

      # Reject a stale set before yielding anything. Bound the traversal to
      # the initial size so a callback can add ports without extending it.
      validate_registrations!

      @registrations.size.times do |index|
        registration = @registrations[index]

        # Only a preceding callback could have invalidated this connection.
        validate_registration!(registration) unless index.zero?

        yield registration.port, registration.events

        return if closed?
      end

      # On normal completion, catch changes to earlier or newly added ports.
      # Do not mask an exception or a non-local exit from the block.
      validate_registrations!
    end

    # Yields registered ports in insertion order, not actual readiness results.
    # Follows the connection validation and iteration rules of `each_registration`.
    def each_port(& : Port ->) : Nil
      each_registration { |port, _| yield port }
    end

    # Yields ports registered for all of *events*, in insertion order.
    # This filters registrations, not readiness. The mask must be nonempty and
    # valid, and even filtered-out registrations are checked for stale connections.
    def each_port(events : Event, & : Port ->) : Nil
      SerialPort.validate_flags!(events, "Invalid event selection")

      each_registration do |port, mask|
        yield port if mask.includes?(events)
      end
    end

    # Returns registered port objects in insertion order. The array is independent
    # of later registration changes, but the port objects are not copied.
    # A closed set returns an empty array; stale registrations raise `ClosedError`.
    def ports : Array(Port)
      result = Array(Port).new(@registrations.size)

      return result if closed?

      each_valid_registration do |registration|
        result << registration.port
      end
      result
    end

    # Returns registered ports matching all of *events*, not readiness results.
    # Like `each_port`, rejects invalid filters and checks all registrations,
    # including those excluded by the filter.
    def ports(events : Event) : Array(Port)
      SerialPort.validate_flags!(events, "Invalid event selection")
      result = [] of Port

      return result if closed?

      each_valid_registration do |registration|
        result << registration.port if registration.includes?(events)
      end
      result
    end

    # Returns an independent, insertion-ordered mapping of registered port
    # objects to their event masks. Keys are compared by object identity, as in
    # registration lookup. The mapping retains the same port objects.
    # A closed set returns an empty hash; stale registrations raise `ClosedError`.
    def to_h : Hash(Port, Event)
      result = Hash(Port, Event)
        .new(initial_capacity: @registrations.size)
        .compare_by_identity

      return result if closed?

      each_valid_registration do |registration|
        result[registration.port] = registration.events
      end
      result
    end

    # Releases the registrations and their port references without closing ports.
    # Closing an already closed set has no effect.
    def close : Nil
      return if closed?

      {% if flag?(:unix) %}
        @descriptors = [] of LibPoll::Descriptor
        @closed = true
        # Wakes a wait on this set from another fiber; it raises `ClosedError`.
        Readiness.close(@readiness_slot)
      {% else %}
        LibSerialPort.free_event_set(@ptr)
        @ptr = Pointer(LibSerialPort::EventSet).null
      {% end %}

      @registrations = [] of Registration
    end

    # Reports the registration count and closed state without accessing ports.
    def inspect(io : IO) : Nil
      io << "#<" << self.class
      io << " registrations=" << @registrations.size
      io << " closed=" << closed?
      io << '>'
    end

    # Formats the same local state as `inspect` without native queries.
    def to_s(io : IO) : Nil
      inspect(io)
    end

    {% unless flag?(:unix) %}
      # :nodoc:
      def finalize
        close
      end
    {% end %}

    # Registers an open port for one or more events. Combine flags in one
    # registration per port. Events must match the port's access mode.
    # Nested registration and waits during registration raise `InvalidStateError`.
    # A native registration failure or connection change during registration closes the set.
    # On Windows, exceeding the native wait limit of 64 handles raises
    # `ArgumentError` without changing the set. TX consumes one handle and
    # RX/error share another handle per port.
    # Returns this set for chaining.
    def add(port : Port, events : Event) : self
      without_reentry { add_registration(port, events) }
      self
    end

    private def without_reentry(&)
      check_idle!
      @busy = true
      begin
        yield
      ensure
        @busy = false
      end
    end

    private def add_registration(port : Port, events : Event) : Nil
      registration = Registration.new(port, port.open_generation, events)

      if find_registration?(port)
        raise ::ArgumentError.new("Combine event flags for the same port")
      end

      SerialPort.validate_flags!(events, "Invalid event selection")
      port.check_event_access!(events)
      raise ClosedError.new("Event set is closed") if closed?
      check_wait_handle_capacity!(events)

      begin
        validate_pending_registration!(registration)
        register_backend(registration)
        validate_registrations!
        validate_pending_registration!(registration)
        # Publish only once the native registration has succeeded. No public
        # wait may run while the two representations are being updated.
        @registrations << registration
      rescue ex
        # A failed registration can leave a partially modified native set.
        close
        raise ex
      end
    end

    private def check_idle! : Nil
      raise InvalidStateError.new("Event registration or result collection is in progress") if @busy
    end

    private def validate_pending_registration!(registration : Registration) : Nil
      validate_registration!(registration)
      raise ClosedError.new("Event set is closed") if closed?
    end

    # Waits until readiness or timeout (`nil` is indefinite). On POSIX only
    # the calling fiber waits; elsewhere the calling thread blocks.
    # Both return normally. Follow with nonblocking I/O.
    # A stale registration closes the set and raises `ClosedError`.
    def wait(timeout : Time::Span? = nil) : Nil
      # Other fibers run during a POSIX wait; keep them from changing the set.
      without_reentry do
        validate_wait!(timeout)

        {% if flag?(:unix) %}
          EventWait.wait(@descriptors, Owners.new(@registrations), timeout, @readiness_slot) { validate_registrations! }
        {% else %}
          EventWait.wait(@ptr, timeout)
        {% end %}
      end
    end

    # Blocks until an observed event or timeout. Returns an independent,
    # insertion-ordered identity-keyed hash of ports with observed events.
    # An empty hash means timeout. See `WaitStatus` for the event flags.
    # Hangup and error events can accompany readiness and occur even when
    # not requested. No data is transferred.
    #
    # Supported on POSIX. Other platforms raise `UnsupportedOperationError`
    # without waiting; use `wait` for portable notification without status.
    def wait_result(timeout : Time::Span? = nil) : Hash(Port, WaitStatus)
      without_reentry { collect_results(nil, timeout) }
    end

    # Like `wait_result`, but reuses an identity-keyed hash. Returns the same
    # hash, empty on timeout or polling failure. Validation errors leave it
    # unchanged. Do not access the destination concurrently with this call.
    # Nested waits or registrations from hash callbacks raise `InvalidStateError`.
    def wait_result_into(results : Hash(Port, WaitStatus), timeout : Time::Span? = nil) : Hash(Port, WaitStatus)
      without_reentry do
        raise ::ArgumentError.new("Results must compare ports by identity") unless results.compare_by_identity?
        collect_results(results, timeout)
      end
    end

    private def collect_results(results : Hash(Port, WaitStatus)?, timeout : Time::Span?) : Hash(Port, WaitStatus)
      validate_wait!(timeout)

      {% if flag?(:unix) %}
        # Hash subclasses can run application code when cleared or populated.
        # Avoid rescanning registrations for an ordinary destination.
        callbacks = results && results.class != Hash(Port, WaitStatus)
        results.clear if results && !results.empty?
        validate_registrations! if callbacks
        count = EventWait.poll_count(@descriptors, Owners.new(@registrations), timeout, @readiness_slot) { validate_registrations! }
        # A capacity hint forces a larger backing allocation for a single key.
        capacity = count > 1 ? count : 0
        result = results || Hash(Port, WaitStatus).new(initial_capacity: capacity).compare_by_identity
        begin
          EventWait.each_ready(@descriptors, count) do |entry, index|
            status = EventWait.status(entry)
            result[@registrations[index].port] = status unless status.none?
            raise ClosedError.new("Event set is closed") if callbacks && closed?
          end
          validate_registrations! if callbacks && count.positive?
        rescue ex
          # A later invalid descriptor must not expose a partial snapshot.
          results.try(&.clear)
          raise ex
        end
        result
      {% else %}
        raise UnsupportedOperationError.new("Wait status is unavailable on this platform")
      {% end %}
    end

    private def validate_wait!(timeout : Time::Span?) : Nil
      validate_registrations!
      raise ::ArgumentError.new("Empty event set") if @registrations.empty?
      Timeout.validate!(timeout, readiness: true)
    end

    private def check_wait_handle_capacity!(events : Event) : Nil
      if limit = native_wait_handle_limit
        if native_wait_handle_count.to_u64 + wait_handle_count(events) > limit
          raise ::ArgumentError.new("Event set exceeds native wait handle limit")
        end
      end
    end

    # sp_add_port_events uses separate native handles for TX and RX/error.
    private def wait_handle_count(events : Event) : UInt32
      count = events.tx_ready? ? 1_u32 : 0_u32
      count += 1_u32 if events.rx_ready? || events.error?
      count
    end

    private def native_wait_handle_limit : UInt32?
      # WaitForMultipleObjects accepts at most MAXIMUM_WAIT_OBJECTS handles.
      {% if flag?(:win32) %}
        64_u32
      {% end %}
    end

    private def native_wait_handle_count : UInt32
      {% if flag?(:unix) %}
        0_u32
      {% else %}
        @ptr.value.count
      {% end %}
    end

    private def register_backend(registration : Registration) : Nil
      {% if flag?(:unix) %}
        descriptor = EventWait.descriptor(registration.port.handle, registration.events)
        validate_pending_registration!(registration)
        @descriptors << descriptor
      {% else %}
        port = registration.port.to_unsafe
        validate_pending_registration!(registration)
        SerialPort.check! LibSerialPort.add_port_events(@ptr, port, registration.events)
      {% end %}
    end

    private def validate_registrations! : Nil
      each_valid_registration { }
    end

    private def find_registration?(port : Port) : Registration?
      match = nil
      # Keep checking after a match: any stale registration invalidates the set.
      each_valid_registration do |registration|
        match = registration if registration.matches?(port)
      end
      match
    end

    private def each_valid_registration(& : Registration ->) : Nil
      raise ClosedError.new("Event set is closed") if closed?

      @registrations.each do |registration|
        validate_registration!(registration)
        yield registration
      end
    end

    private def validate_registration!(registration : Registration) : Nil
      unless registration.current?
        close
        raise ClosedError.new("A registered port was closed")
      end
    end
  end
end
