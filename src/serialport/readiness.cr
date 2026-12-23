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
  # A wait uses a private kqueue or epoll instance that watches the borrowed
  # descriptors, and asks Crystal's event loop to wait until that instance
  # becomes readable. The event loop only ever sees the instance, never a
  # descriptor owned by libserialport. Ports and event sets keep their
  # instances in a `Slot` and reuse them across waits, so the event loop
  # keeps them registered; a wait changes what it watches only when needed.
  # Cancellation fires a user event inside the instance, under the registry
  # lock, and the waiter unregisters before the instance can be closed, so a
  # cancel never touches a closed descriptor.
  #
  # Before Crystal 1.22, where `EV_RECEIPT` appeared in its bindings, the
  # kqueue event loop could not register a kqueue, since it also asks for
  # write events and failed the whole registration when they were refused.
  # There, a wait on one descriptor hands the event loop a close-on-exec
  # duplicate that only the waiting fiber uses, and cancellation closes it,
  # which Crystal supports while a fiber waits on it. A wait on several
  # descriptors, or for errors only, polls every `FALLBACK_INTERVAL` instead:
  # a read wait on the duplicate would end at once while input is pending.
  #
  # A wakeup is only a hint: callers must check the actual state with a
  # nonblocking operation or a zero-timeout poll.
  module Readiness
    # The port a wait serves, on the connection it started with. Only a wait
    # holds one: a kept poller remembers the generation alone, so it never
    # keeps a port from being collected.
    record Owner, port : Port, generation : UInt64 do
      def live? : Bool
        port.same_connection?(generation)
      end
    end

    # What a wait watches a descriptor for.
    enum Interest
      Read
      Write
      # Errors and hangups only, without a readiness direction.
      Error
    end

    record Target, fd : LibC::Int, interest : Interest, owner : Owner

    # Upper bound for one wait when no poller can watch the descriptors, so a
    # failure to register them degrades to polling instead of spinning.
    FALLBACK_INTERVAL = 10.milliseconds

    # Longest single suspension. Callers poll again after every wakeup, so a
    # readiness change the poller misses delays them by at most this long.
    MAX_SUSPENSION = 1.second

    @@fallback_reported = Atomic(Bool).new(false)

    @@lock = Mutex.new

    # Holds pollers reused across the waits of one port or event set: one
    # for each of up to `CAPACITY` concurrent waits, so a reader and a
    # writer on one port each keep theirs. The registry lock guards every
    # field.
    class Slot
      CAPACITY = 2

      protected getter leases = [] of Lease
      # Pollers of the waits in progress, kept or not, that use this slot or,
      # for a port's slot, serve the port: `Readiness.close` and
      # `Readiness.cancel` trigger them.
      protected getter waiters = [] of Poller
      # Whether `Readiness.close` ended the slot; its waits end at once.
      protected property? closed = false

      # One kept poller; a busy lease belongs to one waiter.
      class Lease
        protected property poller : Poller?
        # Generations of the distinct owners, in order, that the poller was
        # built for. Generations are unique across ports, and holding no
        # port leaves a dropped one collectable.
        protected getter generations = [] of UInt64
        protected property? busy = false
        protected property? retiring = false

        # Whether the poller was built for the owners of *targets*. Another
        # connection may reuse descriptor numbers, so it needs a new poller.
        protected def built_for?(targets : Indexable(Target)) : Bool
          index = 0
          targets.each do |target|
            generation = target.owner.generation
            next if index.positive? && generations[index - 1] == generation
            return false unless generations[index]? == generation
            index += 1
          end
          index == generations.size
        end

        protected def build_for(targets : Indexable(Target)) : Nil
          discard
          targets.each do |target|
            generation = target.owner.generation
            generations << generation unless generations.last? == generation
          end
        end

        protected def discard : Nil
          poller.try(&.close)
          self.poller = nil
          generations.clear
        end
      end

      # Claims an idle lease for *targets*, preferring one built for them,
      # or adds one below `CAPACITY`. Returns `nil` if every lease is busy.
      protected def claim(targets : Indexable(Target)) : Lease?
        lease = nil
        leases.each do |candidate|
          next if candidate.busy?
          lease = candidate
          break if candidate.built_for?(targets)
        end
        lease ||= Lease.new.tap { |added| leases << added } if leases.size < CAPACITY
        return unless lease

        lease.busy = true
        lease.build_for(targets) unless lease.built_for?(targets)
        lease
      end
    end

    # Waits for *target* until it may be ready, the timeout expires or its
    # owner cancels its waits, reusing the poller of the target's port.
    # `nil` waits indefinitely. Returns `false` only if the wait ended
    # without any event: on timeout, or at once for an owner whose
    # connection changed.
    def self.wait(target : Target, timeout : Time::Span?) : Bool
      wait_any(StaticArray[target], timeout, target.owner.port.readiness_slot)
    end

    # Waits until any target may be ready, the timeout expires or an owner
    # cancels its waits. Returns at once if an owner's connection changed:
    # the check runs under the registry lock that `cancel` takes, so a wait
    # either sees the change or is registered in time to be cancelled.
    #
    # Reuses a poller kept in *slot*, unless `Slot::CAPACITY` other waits
    # are using them.
    # Like `wait`, returns `false` only if the wait ended without any event.
    # Polling fallbacks return `true`: a target may be ready.
    def self.wait_any(targets : Indexable(Target), timeout : Time::Span?, slot : Slot? = nil) : Bool
      raise ::ArgumentError.new("No readiness targets") if targets.empty?
      # Skip building a poller or sleeping for an owner known to be stale or
      # a closed slot; `acquire` and `register` check again under the lock.
      return false if over?(targets, slot)

      kept = slot
      if Poller::SINGLE_TARGET
        unless duplicable?(targets)
          poll_interval(timeout)
          return true
        end
        kept = nil
      end

      lease = poller = nil
      registered = armed = false

      begin
        if kept
          return false unless claimed = acquire(kept, targets)
          lease, poller = claimed
          registered = !poller.nil?
        end

        poller ||= Poller.new.tap { |built| lease.try(&.poller = built) }
        poller.arm(targets)
        armed = true

        registered ||= register(poller, targets, slot)
        return false unless registered

        poller.wait(timeout ? Math.min(timeout, MAX_SUSPENSION) : MAX_SUSPENSION)
      rescue error : OSError
        # A port closed meanwhile can leave a stale descriptor: no fallback.
        return false unless targets.all?(&.owner.live?)

        fallback(timeout, error)
        true
      ensure
        finish(poller, targets, slot, lease, registered: registered, armed: armed)
      end
    end

    # Wakes every fiber waiting on behalf of *port* and retires the port's
    # poller. Call it after the port leaves its connection, so waits
    # registering later see the change. The descriptors they borrowed are
    # left untouched.
    def self.cancel(port : Port) : Nil
      @@lock.synchronize { cancel_locked(port) }
    end

    private def self.cancel_locked(port : Port) : Nil
      slot = port.readiness_slot
      slot.waiters.each(&.trigger)
      retire_locked(slot)
    end

    # Ends *slot* for good: wakes the waits using it, which return `false`
    # like waits of a stale owner, as does every later wait with it, and
    # closes its pollers, each once no wait is using it.
    def self.close(slot : Slot) : Nil
      @@lock.synchronize do
        slot.closed = true
        slot.waiters.each(&.trigger)
        retire_locked(slot)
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
      poll_interval(timeout)
    end

    # Sleeps for one polling interval, capped at *timeout*: every wait
    # that polls instead of watching descriptors does.
    private def self.poll_interval(timeout : Time::Span?) : Nil
      sleep(timeout ? Math.min(timeout, FALLBACK_INTERVAL) : FALLBACK_INTERVAL)
    end

    # Whether a wait on *targets* ends as soon as one may be ready, instead
    # of polling at intervals.
    def self.watchable?(targets : Indexable(Target)) : Bool
      !Poller::SINGLE_TARGET || duplicable?(targets)
    end

    # Whether a wait is over before it starts: an owner left its connection
    # or *slot* was closed.
    private def self.over?(targets : Indexable(Target), slot : Slot?) : Bool
      !targets.all?(&.owner.live?) || (slot.nil? ? false : slot.closed?)
    end

    # Whether a duplicate can watch *targets*: one direction of one
    # descriptor. A read wait on a duplicate would end at once for an
    # error-only target with input pending.
    private def self.duplicable?(targets : Indexable(Target)) : Bool
      targets.size == 1 && !targets.first.interest.error?
    end

    # Claims a lease of *slot* for one wait, in one critical section with
    # the liveness check and, for a kept poller, its registration. Returns
    # `nil` if an owner left its connection. Otherwise returns the lease
    # (`nil` when every lease is busy) and its registered poller (`nil` to
    # build one). A kept poller registered before `arm` still sees a cancel:
    # its cancel event does not depend on what it watches.
    private def self.acquire(slot : Slot, targets : Indexable(Target)) : {Slot::Lease?, Poller?}?
      @@lock.synchronize do
        return if slot.closed?

        unless targets.all?(&.owner.live?)
          # Pollers built for a connection that ended are of no further use.
          slot.leases.each do |lease|
            next if lease.busy?
            lease.discard if targets.any? { |target| !target.owner.live? && lease.generations.includes?(target.owner.generation) }
          end
          return
        end

        return {nil, nil} unless lease = slot.claim(targets)
        poller = lease.poller
        register_locked(poller, targets, slot) if poller
        {lease, poller}
      end
    end

    # Ends a wait in one critical section: unregisters *poller* and frees
    # *lease*, whose poller is closed if it failed to arm, was retired
    # meanwhile, was triggered (its cancel event stays pending), or serves an
    # owner that left its connection: a close that found the lease idle
    # cannot retire a poller built after it. A temporary poller is closed.
    private def self.finish(poller : Poller?, targets : Indexable(Target), slot : Slot?, lease : Slot::Lease?, *, registered : Bool, armed : Bool) : Nil
      if registered || lease
        @@lock.synchronize do
          unregister_locked(poller, targets, slot) if poller && registered
          if lease
            lease.busy = false
            # The lease was built for the owners of *targets*.
            if !armed || lease.retiring? || lease.poller.try(&.triggered?) || !targets.all?(&.owner.live?)
              lease.retiring = false
              lease.discard
            end
          end
        end
      end
      poller.try(&.close) unless lease
    end

    private def self.retire_locked(slot : Slot) : Nil
      slot.leases.each do |lease|
        if lease.busy?
          lease.retiring = true
        else
          lease.discard
        end
      end
    end

    # Returns `false`, registering nothing, if an owner's connection changed
    # or *slot* was closed.
    private def self.register(poller : Poller, targets : Indexable(Target), slot : Slot?) : Bool
      @@lock.synchronize do
        return false if over?(targets, slot)

        register_locked(poller, targets, slot)
        true
      end
    end

    # Lists *poller* in *slot* and in the slot of each target's port, so
    # closing either wakes it. The lists are reused: nothing is allocated.
    private def self.register_locked(poller : Poller, targets : Indexable(Target), slot : Slot?) : Nil
      slot.waiters << poller if slot
      targets.each do |target|
        waiters = target.owner.port.readiness_slot.waiters
        waiters << poller unless waiters.includes?(poller)
      end
    end

    private def self.unregister_locked(poller : Poller, targets : Indexable(Target), slot : Slot?) : Nil
      slot.waiters.delete(poller) if slot
      targets.each { |target| target.owner.port.readiness_slot.waiters.delete(poller) }
    end

    # What a poller watches one descriptor for.
    @[Flags]
    enum Watch : UInt8
      Read
      Write
      # Errors and hangups, when watching no direction.
      Hangup

      # Fills *watches* with what to watch each descriptor of *targets* for,
      # in order of first appearance, and returns it. Waits watch a few
      # descriptors, so a reused array searched linearly beats a hash.
      def self.collect(targets : Indexable(Target), watches : Watches) : Watches
        watches.clear
        targets.each do |target|
          watch = case target.interest
                  in .read?  then Read
                  in .write? then Write
                  in .error? then Hangup
                  end
          if index = watches.index { |(watched, _)| watched == target.fd }
            watches[index] = {target.fd, watches[index][1] | watch}
          else
            watches << {target.fd, watch}
          end
        end

        # Watching a direction also reports errors and hangups.
        watches.map! do |(descriptor, watch)|
          {descriptor, watch & (Read | Write) == None ? watch : watch & ~Hangup}
        end
      end

      # What *watches* watches *fd* for; `None` if it is not watched.
      def self.find(watches : Watches, fd : LibC::Int) : Watch
        watches.each { |(watched, watch)| return watch if watched == fd }
        None
      end
    end

    alias Watches = Array({LibC::Int, Watch})

    # A private kqueue or epoll instance watching borrowed descriptors, with
    # a user event for cancellation. Level-triggered for readiness, so
    # readiness that predates a wait still wakes it. `arm` changes what it
    # watches and raises `OSError` when the platform cannot watch a
    # descriptor (for example, a regular file under epoll); what it watches
    # is unknown then, so the caller closes it.
    class Poller
      def self.check!(result : LibC::Int) : LibC::Int
        return result unless result == -1

        error = Errno.value
        raise OSError.new(error.message, error.value)
      end

      # Events retrieved at most per drain; any pending event ends a wait.
      private DRAIN_CAPACITY = 8

      # Whether `trigger` was called: the cancel event stays pending, so a
      # triggered poller must not serve another wait. Guarded by the
      # registry lock, which `trigger` is called under.
      getter? triggered = false

      {% if (flag?(:darwin) || flag?(:bsd)) && !(LibC.has_constant?(:EV_RECEIPT) && LibC.has_constant?(:EVFILT_USER)) %}
        # Hands the event loop a duplicate of one descriptor instead.
        SINGLE_TARGET = true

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

        @io : IO::FileDescriptor?
        @interest = Interest::Read

        def initialize
        end

        def arm(targets : Indexable(Target)) : Nil
          raise ::ArgumentError.new("A duplicate watches one descriptor") unless targets.size == 1

          target = targets.first
          @interest = target.interest
          # Atomically close-on-exec, so a concurrent exec cannot inherit it.
          fd = Poller.check!(LibC.fcntl(target.fd, F_DUPFD_CLOEXEC, 0))
          @io = IO::FileDescriptor.new(handle: fd, close_on_finalize: true)
        end

        # Closing the duplicate resumes the fiber waiting on it.
        def trigger : Nil
          @triggered = true
          close
        end

        def close : Nil
          @io.try(&.close)
        rescue
          # The duplicate is private; a failed close cannot affect any port.
        end

        # Returns `false` on timeout.
        def wait(timeout : Time::Span?) : Bool
          io = @io
          return true if io.nil? || io.closed?

          if @interest.write?
            io.write_timeout = timeout
            Crystal::EventLoop.current.wait_writable(io)
          else
            io.read_timeout = timeout
            Crystal::EventLoop.current.wait_readable(io)
          end
          true
        rescue IO::TimeoutError
          # The caller observes the expired deadline.
          false
        rescue error
          # A cancelled wait, or a duplicate the event loop rejected.
          Readiness.fallback(timeout, error) unless io.nil? || io.closed?
          true
        end
      {% else %}
        SINGLE_TARGET = false

        @io : IO::FileDescriptor
        # What the instance watches, and a buffer for what the next wait
        # watches; `arm` swaps them, so a reused poller allocates nothing.
        @watches = Watches.new
        @next_watches = Watches.new

        {% if flag?(:darwin) || flag?(:bsd) %}
          CANCEL_IDENTIFIER = 0

          # Reused change and receipt buffers; a poller serves one wait at a time.
          @changes = [] of LibC::Kevent
          @receipts = [] of LibC::Kevent
          @hangups = false

          # Read filter flag: wake only when this many bytes are buffered.
          NOTE_LOWAT = 0x0001_u32

          def initialize
            {% if LibC.has_method?(:kqueue1) %}
              fd = Poller.check!(LibC.kqueue1(LibC::O_CLOEXEC))
            {% else %}
              fd = Poller.check!(LibC.kqueue)
              # A kqueue is not inherited across fork; mark it anyway.
              LibC.fcntl(fd, LibC::F_SETFD, LibC::FD_CLOEXEC)
            {% end %}
            @io = IO::FileDescriptor.new(handle: fd, close_on_finalize: true)

            begin
              change = kevent(CANCEL_IDENTIFIER, LibC::EVFILT_USER, LibC::EV_ADD | LibC::EV_CLEAR)
              Poller.check!(LibC.kevent(fd, pointerof(change), 1, nil, 0, nil))
            rescue ex
              close
              raise ex
            end
          end

          # Re-arms readiness watches on every wait, deleting and re-adding
          # them in one change list. Deleting drops events left from earlier
          # waits, so a new event always reaches the event loop, without
          # retrieving events: on macOS, retrieving events from a kqueue
          # delays the next wakeup through the event loop by about 12 µs.
          # Every delete comes before every add: the event loop sees the
          # instance become readable only when its queue was empty, so a
          # filter re-added (and ready) while another's old event is still
          # queued would not wake it.
          #
          # Error-only watches stay registered: re-adding one fires at once on
          # a tty with buffered data. A wait including one retrieves pending
          # events instead (see `drain`).
          def arm(targets : Indexable(Target)) : Nil
            watches = Watch.collect(targets, @next_watches)
            changes = @changes.clear

            {true, false}.each do |deleting|
              @watches.each do |(descriptor, watch)|
                filter_changes(changes, descriptor, watch, Watch.find(watches, descriptor), deleting)
              end
              watches.each do |(descriptor, watch)|
                filter_changes(changes, descriptor, Watch::None, watch, deleting) if Watch.find(@watches, descriptor).none?
              end
            end

            @watches, @next_watches = watches, @watches
            @hangups = watches.any?(&.[1].hangup?)
            return if changes.empty?

            receipts = @receipts
            (changes.size - receipts.size).times { receipts << LibC::Kevent.new }

            count = Poller.check!(LibC.kevent(@io.fd, changes.to_unsafe, changes.size, receipts.to_unsafe, changes.size, nil))
            count.times do |index|
              receipt = receipts.unsafe_fetch(index)
              next unless receipt.flags.bits_set?(LibC::EV_ERROR) && receipt.data != 0
              # A closed descriptor has already left the instance.
              next if receipt.data.in?(Errno::ENOENT.value, Errno::EBADF.value) && deleting?(changes, receipt)

              error = Errno.new(receipt.data.to_i32)
              raise OSError.new(error.message, error.value)
            end
          end

          def trigger : Nil
            @triggered = true
            change = kevent(CANCEL_IDENTIFIER, LibC::EVFILT_USER, 0, LibC::NOTE_TRIGGER)
            LibC.kevent(@io.fd, pointerof(change), 1, nil, 0, nil)
          end

          def close : Nil
            @io.close
          rescue
            # The instance is private; a failed close cannot affect any port.
          end

          # Retrieves pending events without waiting, when watching for
          # hangups: an edge-triggered event left from an earlier wait would
          # keep new ones from reaching the event loop. Returns whether any
          # event was pending.
          private def drain : Bool
            return false unless @hangups

            events = uninitialized LibC::Kevent[DRAIN_CAPACITY]
            zero = LibC::Timespec.new
            LibC.kevent(@io.fd, nil, 0, events.to_unsafe, DRAIN_CAPACITY, pointerof(zero)) > 0
          end

          # Appends the changes from *before* to *after* for one descriptor,
          # re-arming readiness filters that stay watched.
          private def filter_changes(changes : Array(LibC::Kevent), fd : LibC::Int, before : Watch, after : Watch, deleting : Bool) : Nil
            if deleting
              changes << kevent(fd, LibC::EVFILT_READ, LibC::EV_DELETE | LibC::EV_RECEIPT) if rearmed_read?(before, after) && read_mode(before)
              changes << kevent(fd, LibC::EVFILT_WRITE, LibC::EV_DELETE | LibC::EV_RECEIPT) if before.write?
              return
            end

            if rearmed_read?(before, after)
              case read_mode(after)
              when :level
                changes << kevent(fd, LibC::EVFILT_READ, LibC::EV_ADD | LibC::EV_RECEIPT)
              when :hangup
                # Edge-triggered with an unreachable low-water mark: hangups
                # and errors wake it; where the low-water mark is ignored (as
                # on ttys), so does each new arrival, once.
                changes << kevent(fd, LibC::EVFILT_READ, LibC::EV_ADD | LibC::EV_CLEAR | LibC::EV_RECEIPT, NOTE_LOWAT, Int32::MAX)
              end
            end
            changes << kevent(fd, LibC::EVFILT_WRITE, LibC::EV_ADD | LibC::EV_RECEIPT) if after.write?
          end

          # Whether the read filter changes: all but a hangup watch that stays.
          private def rearmed_read?(before : Watch, after : Watch) : Bool
            !(read_mode(before) == :hangup && read_mode(after) == :hangup)
          end

          private def read_mode(watch : Watch) : Symbol?
            if watch.read?
              :level
            elsif watch.hangup?
              :hangup
            end
          end

          private def deleting?(changes : Array(LibC::Kevent), receipt : LibC::Kevent) : Bool
            changes.any? do |change|
              change.ident == receipt.ident && change.filter == receipt.filter &&
                change.flags.bits_set?(LibC::EV_DELETE)
            end
          end

          private def kevent(ident, filter, flags, fflags = 0, data = 0) : LibC::Kevent
            event = LibC::Kevent.new
            event.ident = typeof(event.ident).new(ident)
            event.filter = filter
            event.flags = flags
            event.fflags = typeof(event.fflags).new(fflags)
            event.data = typeof(event.data).new(data)
            event
          end
        {% elsif flag?(:linux) || flag?(:solaris) %}
          @cancel : LibC::Int

          def initialize
            fd = Poller.check!(LibC.epoll_create1(LibC::EPOLL_CLOEXEC))
            @io = IO::FileDescriptor.new(handle: fd, close_on_finalize: true)
            @cancel = LibC.eventfd(0, LibC::EFD_CLOEXEC)

            begin
              Poller.check!(@cancel)
              control(LibC::EPOLL_CTL_ADD, @cancel, LibC::EPOLLIN)
            rescue ex
              close
              raise ex
            end
          end

          def arm(targets : Indexable(Target)) : Nil
            watches = Watch.collect(targets, @next_watches)
            return if watches == @watches

            @watches.each do |(descriptor, _)|
              # A closed descriptor has already left the instance.
              LibC.epoll_ctl(@io.fd, LibC::EPOLL_CTL_DEL, descriptor, nil) if Watch.find(watches, descriptor).none?
            end
            watches.each do |(descriptor, watch)|
              before = Watch.find(@watches, descriptor)
              if before.none?
                control(LibC::EPOLL_CTL_ADD, descriptor, mask(watch))
              elsif before != watch
                control(LibC::EPOLL_CTL_MOD, descriptor, mask(watch))
              end
            end
            @watches, @next_watches = watches, @watches
          end

          def trigger : Nil
            @triggered = true
            value = 1_u64
            LibC.write(@cancel, pointerof(value), sizeof(UInt64))
          end

          # Slots keep pollers between waits, so a port or event set dropped
          # without closing leaves one to the collector. The instance closes
          # itself; the cancel eventfd is a plain descriptor.
          def finalize
            close_cancel
          end

          def close : Nil
            close_cancel
            begin
              @io.close
            rescue
              # The instance is private; a failed close cannot affect any port.
            end
          end

          # Closes the cancel eventfd at most once, so a later close or
          # collection cannot close a descriptor that reused its number.
          private def close_cancel : Nil
            cancel, @cancel = @cancel, -1
            LibC.close(cancel) unless cancel == -1
          end

          # Retrieves pending events without waiting. Returns whether any was.
          private def drain : Bool
            events = uninitialized LibC::EpollEvent[DRAIN_CAPACITY]
            LibC.epoll_wait(@io.fd, events.to_unsafe, DRAIN_CAPACITY, 0) > 0
          end

          # Errors and hangups are always reported, even with no direction.
          private def mask(watch : Watch) : UInt32
            events = 0_u32
            events |= LibC::EPOLLIN if watch.read?
            events |= LibC::EPOLLOUT if watch.write?
            events
          end

          private def control(operation : LibC::Int, target_fd : LibC::Int, events : UInt32) : Nil
            event = LibC::EpollEvent.new(events: events)
            event.data.fd = target_fd
            Poller.check!(LibC.epoll_ctl(@io.fd, operation, target_fd, pointerof(event)))
          end
        {% else %}
          def initialize
            raise OSError.new("No readiness poller on this platform", Errno::ENOSYS.value)
          end

          def arm(targets : Indexable(Target)) : Nil
          end

          def trigger : Nil
          end

          def close : Nil
          end

          private def drain : Bool
            false
          end
        {% end %}

        # Suspends the calling fiber until the instance reports an event or
        # the timeout expires. Returns `false` on timeout.
        #
        # Pending events are retrieved first: a reused instance may hold
        # events from earlier waits, which would otherwise keep it from
        # signalling new ones to the event loop.
        def wait(timeout : Time::Span?) : Bool
          return true if drain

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
