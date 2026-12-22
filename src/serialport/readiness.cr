{% skip_file unless flag?(:unix) %}

{% if flag?(:darwin) || flag?(:bsd) %}
  require "c/sys/event"
  require "c/fcntl"
{% elsif flag?(:linux) || flag?(:solaris) %}
  require "c/sys/epoll"
  require "c/sys/eventfd"
{% end %}

module SerialPort
  # :nodoc:
  #
  # Suspends only the calling fiber until a descriptor may be ready, so other
  # fibers on the same thread keep running.
  #
  # Each wait builds a private kqueue or epoll instance that watches the
  # borrowed descriptors, and asks Crystal's event loop to wait until that
  # instance becomes readable. The event loop only ever sees the instance,
  # which the waiting fiber alone creates and closes, never a descriptor
  # owned by libserialport. Cancellation fires a user event inside the
  # instance, under the registry lock, and the waiter unregisters before it
  # closes the instance, so a cancel never touches a closed descriptor.
  #
  # Before Crystal 1.22, where `EV_RECEIPT` appeared in its bindings, the
  # kqueue event loop could not register a kqueue, since it also asks for
  # write events and failed the whole registration when they were refused.
  # There, a wait on one descriptor hands the event loop a close-on-exec
  # duplicate that only the waiting fiber uses, and cancellation closes it,
  # which Crystal supports while a fiber waits on it. A wait on several
  # descriptors polls every `FALLBACK_INTERVAL` instead.
  #
  # A wakeup is only a hint: callers must check the actual state with a
  # nonblocking operation or a zero-timeout poll.
  module Readiness
    # The port a wait serves, on the connection it started with.
    record Owner, port : Port, generation : UInt64 do
      def key : UInt64
        port.object_id
      end

      def live? : Bool
        port.same_connection?(generation)
      end
    end

    record Target, fd : LibC::Int, write : Bool, owner : Owner

    # Upper bound for one wait when no poller can watch the descriptors, so a
    # failure to register them degrades to polling instead of spinning.
    FALLBACK_INTERVAL = 10.milliseconds

    # Longest single suspension. Callers poll again after every wakeup, so a
    # readiness change the poller misses delays them by at most this long.
    MAX_SUSPENSION = 1.second

    @@fallback_reported = Atomic(Bool).new(false)

    @@pending = Hash(UInt64, Array(Poller)).new
    @@lock = Mutex.new

    # Waits for *target* until it may be ready, the timeout expires or its
    # owner cancels its waits. `nil` waits indefinitely. Returns `false` only
    # if the wait ended without any event: on timeout, or at once for an
    # owner whose connection changed.
    def self.wait(target : Target, timeout : Time::Span?) : Bool
      wait_any(StaticArray[target], timeout)
    end

    # Waits until any target may be ready, the timeout expires or an owner
    # cancels its waits. Returns at once if an owner's connection changed:
    # the check runs under the registry lock that `cancel` takes, so a wait
    # either sees the change or is registered in time to be cancelled.
    #
    # Like `wait`, returns `false` only if the wait ended without any event.
    # Polling fallbacks return `true`: a target may be ready.
    def self.wait_any(targets : Indexable(Target), timeout : Time::Span?) : Bool
      raise ::ArgumentError.new("No readiness targets") if targets.empty?

      {% if (flag?(:darwin) || flag?(:bsd)) && !LibC.has_constant?(:EV_RECEIPT) %}
        if targets.size > 1
          sleep(timeout ? Math.min(timeout, FALLBACK_INTERVAL) : FALLBACK_INTERVAL)
          return true
        end
      {% end %}

      begin
        poller = Poller.new(targets)
      rescue error : OSError
        # A port closed meanwhile can leave a stale descriptor: no fallback.
        return false unless targets.all?(&.owner.live?)
        fallback(timeout, error)
        return true
      end

      begin
        return false unless register(poller, targets)
        poller.wait(timeout ? Math.min(timeout, MAX_SUSPENSION) : MAX_SUSPENSION)
      ensure
        unregister(poller, targets)
        poller.close
      end
    end

    # Wakes every fiber waiting on behalf of *port*. Call it after the port
    # leaves its connection, so waits registering later see the change. The
    # descriptors they borrowed are left untouched.
    def self.cancel(port : Port) : Nil
      @@lock.synchronize do
        @@pending.delete(port.object_id).try &.each(&.trigger)
      end
    end

    # Sleeps for at most `FALLBACK_INTERVAL`, when no poller can be used.
    # The first fallback in the process is logged.
    def self.fallback(timeout : Time::Span?, error : Exception) : Nil
      unless @@fallback_reported.swap(true)
        Log.warn(exception: error) do
          "Cannot wait for descriptor readiness; polling every #{FALLBACK_INTERVAL.total_milliseconds.to_i} ms instead"
        end
      end
      sleep(timeout ? Math.min(timeout, FALLBACK_INTERVAL) : FALLBACK_INTERVAL)
    end

    # Returns `false`, registering nothing, if an owner's connection changed.
    private def self.register(poller : Poller, targets : Indexable(Target)) : Bool
      @@lock.synchronize do
        return false unless targets.all?(&.owner.live?)

        targets.each do |target|
          pollers = @@pending[target.owner.key] ||= [] of Poller
          pollers << poller unless pollers.includes?(poller)
        end
        true
      end
    end

    private def self.unregister(poller : Poller, targets : Indexable(Target)) : Nil
      @@lock.synchronize do
        targets.each do |target|
          next unless pollers = @@pending[target.owner.key]?
          pollers.delete(poller)
          @@pending.delete(target.owner.key) if pollers.empty?
        end
      end
    end

    # A private kqueue or epoll instance watching borrowed descriptors, with
    # a user event for cancellation. Level-triggered, so readiness that
    # predates the wait still wakes it. Construction raises `OSError` when
    # the platform cannot watch the descriptors (for example, a regular file
    # under epoll).
    class Poller
      def self.check!(result : LibC::Int) : LibC::Int
        return result unless result == -1

        error = Errno.value
        raise OSError.new(error.message, error.value)
      end

      @io : IO::FileDescriptor

      {% if (flag?(:darwin) || flag?(:bsd)) && !LibC.has_constant?(:EV_RECEIPT) %}
        {%
          dupfd_cloexec = if flag?(:darwin)
                            67
                          elsif flag?(:freebsd) || flag?(:dragonfly)
                            17
                          elsif flag?(:netbsd)
                            12
                          elsif flag?(:openbsd)
                            10
                          end
        %}
        F_DUPFD_CLOEXEC = {{ dupfd_cloexec }}

        @write : Bool

        def initialize(targets : Indexable(Target))
          target = targets.first
          @write = target.write
          # Atomically close-on-exec, so a concurrent exec cannot inherit it.
          fd = Poller.check!(LibC.fcntl(target.fd, F_DUPFD_CLOEXEC, 0))
          @io = IO::FileDescriptor.new(handle: fd, close_on_finalize: true)
        end

        # Closing the duplicate resumes the fiber waiting on it.
        def trigger : Nil
          close
        end

        def close : Nil
          @io.close
        rescue
          # The duplicate is private; a failed close cannot affect any port.
        end

        # Returns `false` on timeout.
        def wait(timeout : Time::Span?) : Bool
          return true if @io.closed?

          if @write
            @io.write_timeout = timeout
            Crystal::EventLoop.current.wait_writable(@io)
          else
            @io.read_timeout = timeout
            Crystal::EventLoop.current.wait_readable(@io)
          end
          true
        rescue IO::TimeoutError
          # The caller observes the expired deadline.
          false
        rescue error
          # A cancelled wait, or a duplicate the event loop rejected.
          Readiness.fallback(timeout, error) unless @io.closed?
          true
        end
      {% elsif flag?(:darwin) || flag?(:bsd) %}
        CANCEL_IDENTIFIER = 0

        {% unless LibC.has_constant?(:EVFILT_USER) %}
          # Without user events, cancellation writes to a pipe instead.
          @wake = StaticArray(LibC::Int, 2).new(-1)
        {% end %}

        def initialize(targets : Indexable(Target))
          {% if LibC.has_method?(:kqueue1) %}
            fd = Poller.check!(LibC.kqueue1(LibC::O_CLOEXEC))
          {% else %}
            fd = Poller.check!(LibC.kqueue)
            # A kqueue is not inherited across fork; mark it anyway.
            LibC.fcntl(fd, LibC::F_SETFD, LibC::FD_CLOEXEC)
          {% end %}
          @io = IO::FileDescriptor.new(handle: fd, close_on_finalize: true)

          begin
            changes = Array(LibC::Kevent).new(targets.size + 1)
            {% if LibC.has_constant?(:EVFILT_USER) %}
              changes << kevent(CANCEL_IDENTIFIER, LibC::EVFILT_USER, LibC::EV_ADD | LibC::EV_CLEAR)
            {% else %}
              Poller.check!(LibC.pipe2(@wake, LibC::O_CLOEXEC | LibC::O_NONBLOCK))
              changes << kevent(@wake[0], LibC::EVFILT_READ, LibC::EV_ADD)
            {% end %}
            targets.each do |target|
              filter = target.write ? LibC::EVFILT_WRITE : LibC::EVFILT_READ
              changes << kevent(target.fd, filter, LibC::EV_ADD)
            end
            Poller.check!(LibC.kevent(fd, changes.to_unsafe, changes.size, nil, 0, nil))
          rescue ex
            close
            raise ex
          end
        end

        def trigger : Nil
          {% if LibC.has_constant?(:EVFILT_USER) %}
            change = kevent(CANCEL_IDENTIFIER, LibC::EVFILT_USER, 0, LibC::NOTE_TRIGGER)
            LibC.kevent(@io.fd, pointerof(change), 1, nil, 0, nil)
          {% else %}
            byte = 1_u8
            LibC.write(@wake[1], pointerof(byte), 1)
          {% end %}
        end

        def close : Nil
          {% unless LibC.has_constant?(:EVFILT_USER) %}
            @wake.each { |end_fd| LibC.close(end_fd) unless end_fd == -1 }
            @wake = StaticArray(LibC::Int, 2).new(-1)
          {% end %}
          @io.close
        rescue
          # The instance is private; a failed close cannot affect any port.
        end

        private def kevent(ident, filter, flags, fflags = 0) : LibC::Kevent
          event = LibC::Kevent.new
          event.ident = typeof(event.ident).new(ident)
          event.filter = filter
          event.flags = flags
          event.fflags = typeof(event.fflags).new(fflags)
          event
        end
      {% elsif flag?(:linux) || flag?(:solaris) %}
        @cancel : LibC::Int

        def initialize(targets : Indexable(Target))
          fd = Poller.check!(LibC.epoll_create1(LibC::EPOLL_CLOEXEC))
          @io = IO::FileDescriptor.new(handle: fd, close_on_finalize: true)
          @cancel = LibC.eventfd(0, LibC::EFD_CLOEXEC)

          begin
            Poller.check!(@cancel)
            control(@cancel, LibC::EPOLLIN)
            # epoll accepts each descriptor once: combine both directions.
            masks = Hash(LibC::Int, UInt32).new(0_u32)
            targets.each do |target|
              masks[target.fd] |= target.write ? LibC::EPOLLOUT : LibC::EPOLLIN
            end
            masks.each { |target_fd, events| control(target_fd, events) }
          rescue ex
            close
            raise ex
          end
        end

        def trigger : Nil
          value = 1_u64
          LibC.write(@cancel, pointerof(value), sizeof(UInt64))
        end

        def close : Nil
          LibC.close(@cancel) unless @cancel == -1
          @cancel = -1
          begin
            @io.close
          rescue
            # The instance is private; a failed close cannot affect any port.
          end
        end

        private def control(target_fd : LibC::Int, events : UInt32) : Nil
          event = LibC::EpollEvent.new(events: events)
          event.data.fd = target_fd
          Poller.check!(LibC.epoll_ctl(@io.fd, LibC::EPOLL_CTL_ADD, target_fd, pointerof(event)))
        end
      {% else %}
        def initialize(targets : Indexable(Target))
          raise OSError.new("No readiness poller on this platform", Errno::ENOSYS.value)
        end

        def trigger : Nil
        end

        def close : Nil
        end
      {% end %}

      {% unless (flag?(:darwin) || flag?(:bsd)) && !LibC.has_constant?(:EV_RECEIPT) %}
        # Suspends the calling fiber until the instance reports an event or
        # the timeout expires. Returns `false` on timeout.
        def wait(timeout : Time::Span?) : Bool
          @io.read_timeout = timeout
          Crystal::EventLoop.current.wait_readable(@io)
          true
        rescue IO::TimeoutError
          # The caller observes the expired deadline.
          false
        rescue error
          # The event loop rejected the instance: degrade to polling.
          Readiness.fallback(timeout, error)
          true
        end
      {% end %}
    end
  end
end
