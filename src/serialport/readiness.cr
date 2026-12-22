{% skip_file unless flag?(:unix) %}

module SerialPort
  private lib LibUnistd
    fun dup(fd : LibC::Int) : LibC::Int
  end

  # :nodoc:
  #
  # Suspends only the calling fiber until a descriptor may be ready, so other
  # fibers on the same thread keep running.
  #
  # Each wait registers a private duplicate of the borrowed descriptor with
  # Crystal's event loop. The duplicate shares the open file description, so
  # its readiness matches the original. The event loop only ever sees a
  # descriptor that Crystal owns and closes itself, never the one owned by
  # libserialport. A wakeup is only a hint: callers must check the actual
  # state with a nonblocking operation or a zero-timeout poll.
  module Readiness
    record Target, fd : LibC::Int, write : Bool, owner : UInt64

    # Upper bound for one wait when the event loop cannot be used, so a
    # failure to register a descriptor degrades to polling instead of spinning.
    FALLBACK_INTERVAL = 10.milliseconds

    @@pending = Hash(UInt64, Array(IO::FileDescriptor)).new
    @@lock = Mutex.new

    # Waits for *target* until it may be ready, the timeout expires or its
    # owner cancels its waits. `nil` waits indefinitely.
    def self.wait(target : Target, timeout : Time::Span?) : Nil
      wait_any([target], timeout)
    end

    # Waits until any target may be ready, the timeout expires or an owner
    # cancels its waits. Remaining waiters are released before returning.
    def self.wait_any(targets : Array(Target), timeout : Time::Span?) : Nil
      raise ::ArgumentError.new("No readiness targets") if targets.empty?

      waiters = [] of {IO::FileDescriptor, Target}
      begin
        targets.each { |target| waiters << {register(target), target} }

        if waiters.size == 1
          only, single = waiters.first
          suspend(only, single.write, timeout)
        else
          done = Channel(Nil).new(waiters.size)
          waiters.each do |waiter, entry|
            spawn(name: "serialport readiness") do
              suspend(waiter, entry.write, timeout)
            ensure
              done.send(nil)
            end
          end
          # Every waiter shares the timeout, so one of them finishes by then.
          done.receive
        end
      ensure
        # Closing a duplicate resumes any waiter still suspended on it.
        waiters.each { |io, target| release(io, target.owner) }
      end
    end

    # Wakes every fiber waiting on behalf of *owner*. Their duplicates are
    # closed; the descriptors they borrowed are left untouched.
    def self.cancel(owner : UInt64) : Nil
      ios = @@lock.synchronize { @@pending.delete(owner) }
      ios.try &.each { |io| close_quietly(io) }
    end

    private def self.register(target : Target) : IO::FileDescriptor
      io = duplicate(target.fd)
      @@lock.synchronize { (@@pending[target.owner] ||= [] of IO::FileDescriptor) << io }
      io
    end

    private def self.release(io : IO::FileDescriptor, owner : UInt64) : Nil
      @@lock.synchronize do
        if ios = @@pending[owner]?
          ios.delete(io)
          @@pending.delete(owner) if ios.empty?
        end
      end
      close_quietly(io)
    end

    private def self.duplicate(fd : LibC::Int) : IO::FileDescriptor
      copy = LibUnistd.dup(fd)
      if copy == -1
        error = Errno.value
        raise OSError.new(error.message, error.value)
      end
      LibC.fcntl(copy, LibC::F_SETFD, LibC::FD_CLOEXEC)
      IO::FileDescriptor.new(handle: copy, close_on_finalize: true)
    end

    private def self.suspend(io : IO::FileDescriptor, write : Bool, timeout : Time::Span?) : Nil
      return if io.closed?

      if write
        io.write_timeout = timeout
        Crystal::EventLoop.current.wait_writable(io)
      else
        io.read_timeout = timeout
        Crystal::EventLoop.current.wait_readable(io)
      end
    rescue IO::TimeoutError
      # The caller observes the expired deadline.
    rescue
      # A cancelled wait or a descriptor the event loop rejects. Back off
      # instead of returning at once, unless the wait was cancelled.
      sleep(timeout ? Math.min(timeout, FALLBACK_INTERVAL) : FALLBACK_INTERVAL) unless io.closed?
    end

    private def self.close_quietly(io : IO::FileDescriptor) : Nil
      io.close
    rescue
      # The duplicate is private; a failed close cannot affect the port.
    end
  end
end
