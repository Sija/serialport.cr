require "./spec_helper"
require "socket"

{% if flag?(:unix) %}
  lib LibPty
    fun posix_openpt(flags : LibC::Int) : LibC::Int
    fun grantpt(fd : LibC::Int) : LibC::Int
    fun unlockpt(fd : LibC::Int) : LibC::Int
    fun ptsname(fd : LibC::Int) : LibC::Char*
  end

  # Yields both ends of a raw pseudo-terminal, or `nil` without one.
  private def with_pty(& : {IO::FileDescriptor, File}? ->) : Nil
    master = LibPty.posix_openpt(LibC::O_RDWR)
    if master < 0 || LibPty.grantpt(master) != 0 || LibPty.unlockpt(master) != 0
      LibC.close(master) unless master < 0
      return yield nil
    end

    # macOS refuses a nonblocking master until the terminal is open.
    File.open(String.new(LibPty.ptsname(master)), "r+") do |terminal|
      controller = IO::FileDescriptor.new(master)
      begin
        terminal.raw!
        yield({controller, terminal})
      ensure
        controller.close
      end
    end
  end

  # Routes the native nonblocking calls to one end of a pipe, so transfers
  # and waits use real descriptors and the real event loop.
  private class PipePort < TestPort
    getter requests = [] of Int32
    # When set, the next native transfers fail with EIO.
    property? failing = false
    # When set, the next native writes fail with EIO; reads are unaffected.
    property? writes_failing = false
    # Turns `writes_failing` on once native transfers have moved this many
    # bytes in total.
    property writes_failing_after : Int32? = nil
    # When set, native transfers report no progress, like a device at EOF
    # that stays readable without a hangup.
    property? stuck = false
    # At most this many bytes per native transfer, when set.
    property limit : Int32? = nil
    # Turn `failing` or `stuck` on once native transfers have moved this
    # many bytes in total, so a spec orders progress before the failure
    # without depending on timing.
    property failing_after : Int32? = nil
    property stuck_after : Int32? = nil
    getter transferred = 0

    @fd : Int32

    def initialize(io : IO::FileDescriptor | Socket)
      super()
      @fd = io.fd
      LibC.fcntl(@fd, LibC::F_SETFL, LibC.fcntl(@fd, LibC::F_GETFL, 0) | LibC::O_NONBLOCK)
    end

    private def native_get_handle(result : Handle*) : SerialPort::ReturnCode
      result.value = @fd
      SerialPort::ReturnCode::Ok
    end

    private def native_nonblocking_read(ptr, size)
      @requests << size.to_i
      injected(write: false) || native_result(LibC.read(@fd, ptr, capped(size)))
    end

    private def native_nonblocking_write(ptr, size)
      @requests << size.to_i
      injected(write: true) || native_result(LibC.write(@fd, ptr, capped(size)))
    end

    # The result of an injected stall or failure, decided before the native
    # call, so that call never moves bytes it does not report.
    private def injected(*, write : Bool) : Int32?
      return 0 if stuck?
      return unless failing? || (write && writes_failing?)

      Errno.value = Errno::EIO
      SerialPort::ReturnCode::ErrFail.value
    end

    private def capped(size)
      limit.try { |most| Math.min(size, LibC::SizeT.new(most)) } || size
    end

    # Mirror libserialport: EAGAIN is no progress, other failures SP_ERR_FAIL.
    private def native_result(count) : Int32
      return Errno.value == Errno::EAGAIN ? 0 : SerialPort::ReturnCode::ErrFail.value if count == -1

      @transferred += count
      failing_after.try { |total| self.failing = true if @transferred >= total }
      writes_failing_after.try { |total| self.writes_failing = true if @transferred >= total }
      stuck_after.try { |total| self.stuck = true if @transferred >= total }
      count.to_i32
    end
  end

  # Whether another fiber made progress while the block ran: a fiber
  # spawned before it can only complete its send if the block suspends the
  # calling fiber. A block that blocks the thread returns `false`, whatever
  # the runner's speed.
  private def lets_other_fibers_run?(&) : Bool
    progressed = Channel(Nil).new(1)
    spawn { progressed.send(nil) }
    yield
    select
    when progressed.receive then true
    else                         false
    end
  end

  # Expects the block's exact transfer to raise `IncompleteTransferError`,
  # not a timeout, with an `EIO` error as cause, after receiving *partial*
  # or sending as many bytes.
  private def expect_cut_short_by_eio(partial : String | Int32, &) : Nil
    error = expect_raises(SerialPort::IncompleteTransferError) { yield }
    error.should_not be_a(SerialPort::TransferTimeoutError)
    if partial.is_a?(String)
      error.partial.should eq(partial.to_slice)
      error.transferred.should eq(partial.bytesize)
    else
      error.transferred.should eq(partial)
    end
    cause = error.cause.should be_a(SerialPort::OSError)
    cause.os_error_code.should eq(Errno::EIO.value)
  end

  # Waits until the block holds, failing the spec if it does not within
  # *limit*, so a spec can order steps on observed progress.
  private def wait_until(limit : Time::Span = 2.seconds, & : -> Bool) : Nil
    started = Time.instant
    until yield
      fail "Condition not met within #{limit}" if started.elapsed >= limit
      sleep 1.millisecond
    end
  end

  private def deliver(writer : IO, data : String, after : Time::Span) : Nil
    spawn do
      sleep after
      writer.write(data.to_slice)
      writer.flush
    end
  end

  # Fills the pipe so the next write must wait for space.
  private def fill(port : SerialPort::Port) : Nil
    chunk = Bytes.new(4096)
    while port.write_nonblock(chunk).positive?
    end
  end

  # Empties the pipe without waiting, so its writer sees space again, and
  # returns what it held.
  private def drain(reader : IO::FileDescriptor | Socket) : String
    fd = reader.fd
    LibC.fcntl(fd, LibC::F_SETFL, LibC.fcntl(fd, LibC::F_GETFL, 0) | LibC::O_NONBLOCK)
    buffer = Bytes.new(65536)
    String.build do |held|
      while (count = LibC.read(fd, buffer, buffer.size)) > 0
        held.write(buffer[0, count])
      end
    end
  end

  describe SerialPort::Port, "cooperative POSIX reads" do
    it "lets other fibers run while read_some waits, then returns the first bytes" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        deliver(writer, "ab", 60.milliseconds)
        data = Bytes.empty
        lets_other_fibers_run? { data = port.read_some(8, 2.seconds) }.should be_true
        data.should eq("ab".to_slice)
        port.close
      end
    end

    it "waits indefinitely without blocking the thread" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        deliver(writer, "abc", 60.milliseconds)
        buffer = Bytes.new(8)
        lets_other_fibers_run? { port.read_some(buffer).should eq(3) }.should be_true
        buffer[0, 3].should eq("abc".to_slice)
        port.close
      end
    end

    it "returns an empty result when read_some times out" do
      IO.pipe do |reader, _|
        port = PipePort.new(reader).tap(&.open(:read))
        elapsed = Time::Span.zero
        ran = lets_other_fibers_run? do
          elapsed = Time.measure { port.read_some(8, 100.milliseconds).should be_empty }
        end
        elapsed.should be >= 95.milliseconds
        ran.should be_true
        port.close
      end
    end

    it "returns the shared empty slice when a timed read receives nothing" do
      IO.pipe do |reader, _|
        port = PipePort.new(reader).tap(&.open(:read))
        {% for method in [:read_up_to, :read_some] %}
          result = port.{{ method.id }}(8, 10.milliseconds)
          result.should be_empty
          result.to_unsafe.should eq(Bytes.empty.to_unsafe)
        {% end %}
        port.close
      end
    end

    it "yields only the received prefix of a caller buffer, and nothing without data" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        {% for method in [:read_up_to, :read_some] %}
          writer.write("ab".to_slice)
          writer.flush
          buffer = Bytes.new(4, 255_u8)
          yielded = nil
          count = port.{{ method.id }}(buffer, 20.milliseconds) do |prefix|
            prefix.to_unsafe.should eq(buffer.to_unsafe)
            yielded = prefix.dup
          end
          count.should eq(2)
          yielded.should eq("ab".to_slice)
          buffer.should eq(Bytes[97, 98, 255, 255])

          port.{{ method.id }}(buffer, 10.milliseconds) { fail "yielded without data" }.should eq(0)
        {% end %}
        port.close
      end
    end

    it "assembles read_up_to from several deliveries, requesting only the remainder" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        # The first attempt finds "ab"; "cd" arrives only once it waits.
        writer.write("ab".to_slice)
        writer.flush
        deliver(writer, "cd", 30.milliseconds)
        port.read_up_to(4, 2.seconds).should eq("abcd".to_slice)
        port.requests.first.should eq(4)
        port.requests.last.should eq(2)
        port.requests.uniq.sort.should eq([2, 4])
        port.close
      end
    end

    it "returns the received prefix when read_up_to times out" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        deliver(writer, "ab", 10.milliseconds)
        elapsed = Time.measure do
          port.read_up_to(4, 150.milliseconds).should eq("ab".to_slice)
        end
        elapsed.should be >= 145.milliseconds
        port.close
      end
    end

    it "keeps partial data on hangup and reports a disconnect without progress" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        spawn do
          writer.write("ab".to_slice)
          writer.flush
          sleep 20.milliseconds
          writer.close
        end
        # Indefinite reads must neither spin nor wait forever after a hangup.
        port.read_up_to(4).should eq("ab".to_slice)
        error = expect_raises(SerialPort::OSError, "Device disconnected") { port.read_up_to(4) }
        error.os_error_code.should eq(Errno::EIO.value)
        expect_raises(SerialPort::OSError, "Device disconnected") { port.read_some(4, 1.second) }
        port.close
      end
    end

    it "reports a disconnect when the device stays readable without delivering data" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        writer.write("ab".to_slice)
        writer.flush
        port.stuck = true
        elapsed = Time.measure do
          expect_raises(SerialPort::OSError, "Device disconnected") { port.read_some(4, 2.seconds) }
        end
        elapsed.should be < 1.second
        port.stuck = false
        port.read_some(4, 1.second).should eq("ab".to_slice)
        port.close
      end
    end

    it "keeps waiting after a periodic re-poll instead of polling every millisecond" do
      IO.pipe do |reader, _|
        port = PipePort.new(reader).tap(&.open(:read))
        idle = SerialPort::Readiness::MAX_SUSPENSION + 300.milliseconds
        port.read_some(4, idle).should be_empty
        # One attempt up front and one after each capped suspension.
        port.requests.size.should be <= 4
        port.close
      end
    end

    it "returns the received prefix when an error follows progress" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        port.failing_after = 2
        writer.write("ab".to_slice)
        # Wakes the read waiting for more once "ab" armed the failure.
        spawn do
          wait_until { port.failing? }
          writer.write("c".to_slice)
        end
        port.read_up_to(4).should eq("ab".to_slice)
        error = expect_raises(SerialPort::OSError) { port.read_up_to(4) }
        error.os_error_code.should eq(Errno::EIO.value)
        port.failing = false
        port.close
      end
    end

    it "reports an exact read cut short by an error as incomplete, with the error as cause" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        port.failing_after = 2
        writer.write("ab".to_slice)
        # Wakes the read waiting for more once "ab" armed the failure.
        spawn do
          wait_until { port.failing? }
          writer.write("c".to_slice)
        end
        # A finite timeout that never expires: the error, not time, ends it.
        expect_cut_short_by_eio("ab") { port.read_fully(4, 5.seconds) }

        # The error does not leak into a later timeout, and the failed reads
        # consumed nothing: "c" is still there.
        port.failing_after = nil
        port.failing = false
        error = expect_raises(SerialPort::TransferTimeoutError) do
          writer.write("d".to_slice)
          writer.flush
          port.read_fully(4, 50.milliseconds)
        end
        error.partial.should eq("cd".to_slice)
        port.close
      end
    end

    {% for timeout in [nil, "5.seconds".id] %}
      it "reports an exact read{{ timeout ? " with a timeout".id : "".id }} cut short by a hangup as incomplete, with the disconnect as cause" do
        IO.pipe do |reader, writer|
          port = PipePort.new(reader).tap(&.open(:read))
          spawn do
            writer.write("ab".to_slice)
            writer.flush
            sleep 20.milliseconds
            writer.close
          end
          expect_cut_short_by_eio("ab") { port.read_fully(4, {{ timeout }}) }
          port.close
        end
      end

      it "reports an exact read{{ timeout ? " with a timeout".id : "".id }} cut short by a persistent EOF as incomplete, with the disconnect as cause" do
        IO.pipe do |reader, writer|
          port = PipePort.new(reader).tap(&.open(:read))
          # "c" stays readable, yet every read after "ab" delivers nothing.
          port.limit = 2
          port.stuck_after = 2
          writer.write("abc".to_slice)
          expect_cut_short_by_eio("ab") { port.read_fully(4, {{ timeout }}) }
          port.close
        end
      end

      it "reports an exact write{{ timeout ? " with a timeout".id : "".id }} cut short by a device that stops accepting as incomplete, with the disconnect as cause" do
        IO.pipe do |reader, writer|
          port = PipePort.new(writer).tap(&.open(:write))
          # Writable throughout, yet every write after "ab" accepts nothing.
          port.limit = 2
          port.stuck_after = 2
          expect_cut_short_by_eio(2) { port.write_fully("abcd", {{ timeout }}) }
          drain(reader).should eq("ab")
          port.close
        end
      end
    {% end %}

    it "keeps a writer's error out of a concurrent reader's timeout" do
      UNIXSocket.pair do |local, remote|
        port = PipePort.new(local).tap(&.open(:read_write))
        result = Channel(Exception).new
        spawn do
          port.read_fully(10, 300.milliseconds)
        rescue ex
          result.send(ex)
        end
        remote.write("abc".to_slice)
        wait_until { port.transferred >= 3 }

        # The write fills the socket and waits for space, which the drain
        # gives only once that progress armed the failure. Only writes fail,
        # so the reader never meets the error.
        port.writes_failing_after = port.transferred + 1
        spawn do
          wait_until { port.writes_failing? }
          buffer = Bytes.new(1 << 20)
          LibC.read(remote.fd, buffer, buffer.size)
        end
        port.write_up_to(Bytes.new(1 << 22, 1_u8)).should be > 0
        port.writes_failing_after = nil
        port.writes_failing = false

        error = result.receive.should be_a(SerialPort::TransferTimeoutError)
        error.partial.should eq("abc".to_slice)
        error.cause.should be_nil
        port.close
      end
    end

    it "returns the received prefix when another fiber closes the port after progress" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        spawn do
          writer.write("ab".to_slice)
          writer.flush
          sleep 20.milliseconds
          port.close
        end
        port.read_up_to(4, 2.seconds).should eq("ab".to_slice)
        port.closed?.should be_true
      end
    end

    it "passes oversized counts and native errors through on the first attempt" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        writer.write("abcd".to_slice)
        writer.flush
        port.read_up_to(2, 1.second).should eq("ab".to_slice)
        port.requests.should eq([2])
        reader.close
        error = expect_raises(SerialPort::OSError) { port.read_some(4) }
        error.os_error_code.should eq(Errno::EBADF.value)
        port.close
      end
    end
  end

  describe SerialPort::Port, "cooperative POSIX writes" do
    it "lets other fibers run while write_up_to waits for output space" do
      IO.pipe do |reader, writer|
        port = PipePort.new(writer).tap(&.open(:write))
        fill(port)
        spawn do
          sleep 50.milliseconds
          # One read frees enough space; another would outlive the pipe.
          reader.read(Bytes.new(65536))
        end
        data = Bytes.new(1024, 7_u8)
        lets_other_fibers_run? { port.write_up_to(data, 2.seconds).should eq(1024) }.should be_true
        port.close
      end
    end

    it "returns the accepted count when an error follows progress" do
      IO.pipe do |reader, writer|
        port = PipePort.new(writer).tap(&.open(:write))
        fill(port)
        # The first drain lets the write progress, which arms the failure.
        # Once armed, the second wakes the write if it refilled the pipe, so
        # it does not wait out a whole suspension before failing.
        port.failing_after = port.transferred + 1
        spawn do
          drain(reader)
          wait_until { port.failing? }
          drain(reader)
        end
        accepted = port.write_up_to(Bytes.new(256 * 1024))
        accepted.should be > 0
        accepted.should be < 256 * 1024
        port.failing = false
        port.close
      end
    end

    it "returns the accepted count when write_up_to times out" do
      IO.pipe do |_, writer|
        port = PipePort.new(writer).tap(&.open(:write))
        fill(port)
        elapsed = Time.measure do
          port.write_up_to(Bytes.new(1024), 100.milliseconds).should be < 1024
        end
        elapsed.should be >= 95.milliseconds
        port.close
      end
    end
  end

  describe SerialPort::Port, "cooperative POSIX waits" do
    it "lets other fibers run during wait and wait_result" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        lets_other_fibers_run? { port.wait(:rx_ready, 60.milliseconds) }.should be_true
        deliver(writer, "a", 40.milliseconds)
        status = SerialPort::WaitStatus::None
        lets_other_fibers_run? { status = port.wait_result(:rx_ready, 2.seconds) }.should be_true
        status.rx_ready?.should be_true
        port.close
      end
    end

    it "waits on error-only selections without blocking the thread" do
      IO.pipe do |reader, _|
        port = PipePort.new(reader).tap(&.open(:read))
        elapsed = Time::Span.zero
        ran = lets_other_fibers_run? do
          elapsed = Time.measure { port.wait_result(:error, 60.milliseconds).timeout?.should be_true }
        end
        elapsed.should be >= 55.milliseconds
        ran.should be_true
        port.close
      end
    end

    it "wakes fibers waiting indefinitely when another fiber closes the port" do
      IO.pipe do |reader, _|
        port = PipePort.new(reader).tap(&.open(:read))
        spawn do
          sleep 30.milliseconds
          port.close
        end
        expect_raises(SerialPort::ClosedError, "reading") { port.read_some(4) }

        port.open(:read)
        spawn do
          sleep 30.milliseconds
          port.close
        end
        expect_raises(SerialPort::ClosedError, "waiting for events") { port.wait(:rx_ready) }

        port.open(:read)
        spawn do
          sleep 30.milliseconds
          port.close
        end
        expect_raises(SerialPort::ClosedError, "waiting for events") { port.wait_result(:rx_ready) }
      end
    end
  end

  describe SerialPort::EventSet, "cooperative POSIX waits" do
    it "lets other fibers run while waiting on several ports" do
      IO.pipe do |first, _|
        IO.pipe do |second, second_writer|
          ports = [first, second].map { |io| PipePort.new(io).tap(&.open(:read)) }
          SerialPort::EventSet.open do |set|
            ports.each { |port| set.add(port, :rx_ready) }
            lets_other_fibers_run? { set.wait(60.milliseconds) }.should be_true

            deliver(second_writer, "x", 40.milliseconds)
            results = {} of SerialPort::Port => SerialPort::WaitStatus
            lets_other_fibers_run? { results = set.wait_result(2.seconds) }.should be_true
            results.keys.should eq([ports[1]])
            results[ports[1]].rx_ready?.should be_true
          end
          ports.each(&.close)
        end
      end
    end

    it "rejects registration from another fiber while a wait is pending" do
      IO.pipe do |first, _|
        IO.pipe do |second, _|
          ports = [first, second].map { |io| PipePort.new(io).tap(&.open(:read)) }
          SerialPort::EventSet.open(ports[0], :rx_ready) do |set|
            outcome = Channel(Exception?).new(1)
            spawn do
              sleep 10.milliseconds
              set.add(ports[1], :rx_ready)
              outcome.send(nil)
            rescue ex
              outcome.send(ex)
            end
            set.wait(60.milliseconds)
            outcome.receive.should be_a(SerialPort::InvalidStateError)
            set.size.should eq(1)
          end
          ports.each(&.close)
        end
      end
    end

    {% for ports in [1, 2] %}
      it "wakes a wait on {{ ports }} port(s) when another fiber closes the set" do
        IO.pipe do |first_reader, _|
          IO.pipe do |second_reader, _|
            ports = [first_reader, second_reader].first({{ ports }}).map { |reader| PipePort.new(reader).tap(&.open(:read)) }
            set = SerialPort::EventSet.new
            ports.each { |port| set.add(port, :rx_ready) }
            spawn do
              sleep 30.milliseconds
              set.close
            end
            elapsed = Time.measure do
              expect_raises(SerialPort::ClosedError, "Event set is closed") { set.wait_result(3.seconds) }
            end
            elapsed.should be < 500.milliseconds
            slot_pollers(set).should be_empty
            ports.each(&.close)
          end
        end
      end
    {% end %}

    it "closes the set when a registered port closes during an indefinite wait" do
      IO.pipe do |first, _|
        IO.pipe do |second, _|
          ports = [first, second].map { |io| PipePort.new(io).tap(&.open(:read)) }
          set = SerialPort::EventSet.new
          ports.each { |port| set.add(port, :rx_ready) }
          spawn do
            sleep 30.milliseconds
            ports[0].close
          end
          expect_raises(SerialPort::ClosedError) { set.wait }
          set.closed?.should be_true
          ports[1].close
        end
      end
    end
  end

  # Counts collected instances, so a spec can tell whether the garbage
  # collector finalized ports dropped while still open.
  private class CollectedPipePort < PipePort
    @@finalized = Atomic(Int32).new(0)

    def self.finalized : Int32
      @@finalized.get
    end

    def finalize
      @@finalized.add(1)
      super
    end
  end

  # Opens *count* ports, gives each a wait that keeps its poller, and drops
  # them, leaving no reference on this fiber's stack.
  @[NoInline]
  private def drop_waited_ports(count : Int32) : Nil
    count.times do
      IO.pipe do |reader, _|
        port = CollectedPipePort.new(reader).tap(&.open(:read))
        port.read_some(4, 1.millisecond).should be_empty
      end
    end
  end

  describe SerialPort::Port, "garbage collection" do
    it "finalizes ports dropped open after a wait kept their poller" do
      before = CollectedPipePort.finalized
      drop_waited_ports(10)
      6.times { GC.collect }
      # The stack is scanned conservatively, so a stray word may keep one.
      (CollectedPipePort.finalized - before).should be >= 8
    end
  end

  module SerialPort::Readiness
    def self.reset_fallback_report : Nil
      @@fallback_reported.set(false)
    end

    @@polls = Atomic(Int32).new(0)

    # Cancels *port*'s waits, as `cancel` does, once each port of
    # *registered* lists that many waits, checking and cancelling under one
    # hold of the registry lock, so no wait can unregister in between.
    # Returns whether it cancelled.
    def self.cancel_once_registered(port : Port, registered : Hash(Port, Int32)) : Bool
      @@lock.synchronize do
        return false unless registered.all? { |(listed, count)| listed.readiness_slot.waiters.size == count }

        cancel_locked(port)
        true
      end
    end

    # How many polling intervals waits have slept, in total.
    def self.polls : Int32
      @@polls.get
    end

    private def self.poll_interval(timeout : Time::Span?) : Nil
      @@polls.add(1)
      previous_def
    end
  end

  # An owner on the current connection of a newly opened port.
  private def live_owner(port = TestPort.new.tap(&.open(:read))) : SerialPort::Readiness::Owner
    SerialPort::Readiness::Owner.new(port, port.@open_generation.get)
  end

  # Whether waits can watch several descriptors at once, reusing pollers.
  private def multi_target? : Bool
    !SerialPort::Readiness::Poller::SINGLE_TARGET
  end

  private def slot_pollers(port : SerialPort::Port | SerialPort::EventSet)
    port.@readiness_slot.@leases.compact_map(&.@poller)
  end

  private def slot_poller(port : SerialPort::Port | SerialPort::EventSet)
    slot_pollers(port).first?
  end

  private def poller_closed?(poller : SerialPort::Readiness::Poller) : Bool
    poller.@io.try(&.closed?) || false
  end

  describe SerialPort::Readiness, "poller reuse" do
    it "reuses one poller across a port's waits and closes it with the port" do
      next pending!("This event loop needs a duplicate of one descriptor") unless multi_target?

      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        port.read_some(4, 20.milliseconds).should be_empty
        first = slot_poller(port).should_not be_nil
        deliver(writer, "a", 20.milliseconds)
        port.read_some(4, 2.seconds).should eq("a".to_slice)
        port.wait_result(:rx_ready, 20.milliseconds).timeout?.should be_true
        slot_poller(port).should be(first)

        port.close
        slot_poller(port).should be_nil
        poller_closed?(first).should be_true

        port.open(:read)
        port.read_some(4, 20.milliseconds).should be_empty
        slot_poller(port).should_not be(first)
        port.close
      end
    end

    it "closes a port's poller only once the wait woken by closing returns" do
      next pending!("This event loop needs a duplicate of one descriptor") unless multi_target?

      IO.pipe do |reader, _|
        port = PipePort.new(reader).tap(&.open(:read))
        retiring = false
        poller_open = false
        spawn do
          sleep 30.milliseconds
          port.close
          retiring = port.@readiness_slot.@leases.any?(&.@retiring)
          poller_open = slot_poller(port).try { |poller| !poller_closed?(poller) } || false
        end
        expect_raises(SerialPort::ClosedError) { port.read_some(4) }
        # With one thread, the woken wait resumes only after the closing
        # fiber's checks; with several, it may return first.
        {% unless flag?(:preview_mt) %}
          retiring.should be_true
          poller_open.should be_true
        {% end %}
        slot_poller(port).should be_nil
      end
    end

    it "alternates directions on one descriptor with the same poller" do
      next pending!("This event loop needs a duplicate of one descriptor") unless multi_target?

      UNIXSocket.pair do |local, remote|
        port = PipePort.new(local).tap(&.open(:read_write))
        poller = nil
        2.times do
          fill(port)
          spawn do
            sleep 30.milliseconds
            drain(remote)
          end
          port.write_up_to(Bytes.new(1024, 1_u8), 2.seconds).should eq(1024)
          drain(remote)

          deliver(remote, "x", 20.milliseconds)
          port.read_some(4, 2.seconds).should eq("x".to_slice)
          poller ||= slot_poller(port)
          slot_poller(port).should be(poller)
        end
        port.close
      end
    end

    it "stops watching a descriptor that a reused poller's next wait leaves out" do
      next pending!("This event loop needs a duplicate of one descriptor") unless multi_target?

      IO.pipe do |first, first_writer|
        IO.pipe do |second, _|
          owner = live_owner
          slot = SerialPort::Readiness::Slot.new
          first_target = StaticArray[SerialPort::Readiness::Target.new(first.fd, :read, owner)]
          second_target = StaticArray[SerialPort::Readiness::Target.new(second.fd, :read, owner)]

          SerialPort::Readiness.wait_any(first_target, 10.milliseconds, slot).should be_false
          poller = slot.@leases.first.@poller.should_not be_nil

          # The first descriptor turns ready, but the next wait watches only
          # the second: it must time out, on the same poller.
          first_writer.write("x".to_slice)
          first_writer.flush
          woke = true
          elapsed = Time.measure { woke = SerialPort::Readiness.wait_any(second_target, 50.milliseconds, slot) }
          woke.should be_false
          elapsed.should be >= 45.milliseconds
          slot.@leases.first.@poller.should be(poller)

          # Watched again, the ready descriptor ends the wait at once.
          elapsed = Time.measure { SerialPort::Readiness.wait_any(first_target, 2.seconds, slot).should be_true }
          elapsed.should be < 100.milliseconds
          slot.@leases.first.@poller.should be(poller)
          SerialPort::Readiness.close(slot)
        end
      end
    end

    it "keeps a poller for each of two concurrent waits on a port" do
      next pending!("This event loop needs a duplicate of one descriptor") unless multi_target?

      UNIXSocket.pair do |local, remote|
        port = PipePort.new(local).tap(&.open(:read_write))
        received = Channel(Bytes).new
        spawn { received.send(port.read_some(4, 2.seconds)) }
        # The reader may run on another thread: wait until it is waiting.
        200.times { slot_poller(port) ? break : sleep(1.millisecond) }
        reader_poller = slot_poller(port).should_not be_nil

        writer_pollers = 2.times.map do
          fill(port)
          spawn do
            sleep 30.milliseconds
            drain(remote)
          end
          port.write_up_to(Bytes.new(1024, 1_u8), 2.seconds).should eq(1024)
          drain(remote)
          slot_pollers(port).should contain(reader_poller)
          (slot_pollers(port) - [reader_poller]).first?
        end.to_a
        writer_pollers.first.should_not be_nil
        writer_pollers.uniq.size.should eq(1)

        remote.write("x".to_slice)
        received.receive.should eq("x".to_slice)
        port.close
        slot_pollers(port).should be_empty
        poller_closed?(reader_poller).should be_true
      end
    end

    it "reuses one poller across an event set's waits and closes it with the set" do
      next pending!("This event loop needs a duplicate of one descriptor") unless multi_target?

      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        set = SerialPort::EventSet.new
        set.add(port, :rx_ready)
        set.wait_result(20.milliseconds).should be_empty
        poller = slot_poller(set).should_not be_nil
        deliver(writer, "a", 20.milliseconds)
        set.wait_result(2.seconds)[port].rx_ready?.should be_true
        slot_poller(set).should be(poller)
        set.close
        slot_poller(set).should be_nil
        port.close
      end
    end

    it "replaces a poller whose cancel event fired" do
      next pending!("This event loop needs a duplicate of one descriptor") unless multi_target?

      IO.pipe do |reader, _|
        port = PipePort.new(reader).tap(&.open(:read))
        port.read_some(4, 20.milliseconds).should be_empty
        triggered = slot_poller(port).should_not be_nil
        triggered.trigger

        # The wakeup it causes is spurious: the read waits again on a new one.
        port.read_some(4, 20.milliseconds).should be_empty
        poller_closed?(triggered).should be_true
        replacement = slot_poller(port).should_not be_nil
        replacement.should_not be(triggered)
        elapsed = Time.measure { port.read_some(4, 100.milliseconds).should be_empty }
        elapsed.should be >= 95.milliseconds
        slot_poller(port).should be(replacement)
        port.close
      end
    end

    it "wakes at once for a descriptor ready before a wait that leaves another's event behind" do
      next pending!("This event loop needs a duplicate of one descriptor") unless multi_target?

      IO.pipe do |first, first_writer|
        IO.pipe do |second, second_writer|
          port = TestPort.new.tap(&.open(:read))
          owner = live_owner(port)
          slot = SerialPort::Readiness::Slot.new
          targets = StaticArray[
            SerialPort::Readiness::Target.new(first.fd, :read, owner),
            SerialPort::Readiness::Target.new(second.fd, :read, owner),
          ]
          # The wakeup for the second pipe leaves its event in the poller.
          second_writer.write_byte(1_u8)
          second_writer.flush
          SerialPort::Readiness.wait_any(targets, 2.seconds, slot).should be_true
          second.read_byte

          first_writer.write_byte(1_u8)
          first_writer.flush
          elapsed = Time.measure { SerialPort::Readiness.wait_any(targets, 2.seconds, slot).should be_true }
          elapsed.should be < 500.milliseconds
          SerialPort::Readiness.close(slot)
          port.close
        end
      end
    end

    it "does not return early for events left from an earlier wait" do
      IO.pipe do |reader, writer|
        owner = live_owner
        target = SerialPort::Readiness::Target.new(reader.fd, :read, owner)
        writer.write("a".to_slice)
        writer.flush
        SerialPort::Readiness.wait(target, 2.seconds).should be_true
        reader.read(Bytes.new(1))

        elapsed = Time.measure { SerialPort::Readiness.wait(target, 100.milliseconds).should be_false }
        elapsed.should be >= 95.milliseconds

        deliver(writer, "b", 30.milliseconds)
        elapsed = Time.measure { SerialPort::Readiness.wait(target, 2.seconds).should be_true }
        elapsed.should be < 1.second
        owner.port.close
      end
    end
  end

  describe SerialPort::Readiness, "error-only selections" do
    it "wakes on a hangup without waking for data" do
      next pending!("This event loop needs a duplicate of one descriptor") unless multi_target?

      IO.pipe do |reader, writer|
        owner = live_owner
        target = SerialPort::Readiness::Target.new(reader.fd, :error, owner)
        writer.write("a".to_slice)
        writer.flush
        # Pipes honor the low-water mark, so data alone never wakes the wait.
        elapsed = Time.measure { SerialPort::Readiness.wait(target, 100.milliseconds).should be_false }
        elapsed.should be >= 95.milliseconds

        spawn do
          sleep 30.milliseconds
          writer.close
        end
        elapsed = Time.measure { SerialPort::Readiness.wait(target, 2.seconds).should be_true }
        elapsed.should be < 1.second
        owner.port.close
      end
    end

    it "waits out an error-only port wait instead of polling, with or without a hangup" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        writer.write("a".to_slice)
        writer.flush
        elapsed = Time.measure { port.wait_result(:error, 100.milliseconds).timeout?.should be_true }
        elapsed.should be >= 95.milliseconds

        # Whether poll reports the hangup without input requested varies
        # (macOS does not); either way, the wait must not end early.
        writer.close
        status = SerialPort::WaitStatus::None
        elapsed = Time.measure { status = port.wait_result(:error, 150.milliseconds) }
        elapsed.should be >= 145.milliseconds unless status.hangup?
        port.close
      end
    end

    it "does not spin on an error-only wait while input is pending" do
      IO.pipe do |reader, writer|
        port = PipePort.new(reader).tap(&.open(:read))
        writer.write(Bytes.new(64, 1_u8))
        writer.flush
        owner = SerialPort::Readiness::Owner.new(port, port.@open_generation.get)
        descriptors = StaticArray[SerialPort::EventWait.descriptor(reader.fd, :error)]
        wakeups = 0
        SerialPort::EventWait.poll_count(descriptors.to_slice, StaticArray[owner], 200.milliseconds, port.@readiness_slot) do
          wakeups += 1
        end
        # At most one wakeup per polling interval.
        wakeups.should be <= 25
        port.close
      end
    end

    it "limits wakeups of an error-only wait on a tty receiving data" do
      with_pty do |pty|
        next pending!("No pseudo-terminal available") unless pty
        controller, terminal = pty
        port = PipePort.new(terminal).tap(&.open(:read))
        feeding = true
        spawn do
          # Stays below the tty input buffer, so every byte arrives.
          250.times do
            break unless feeding
            controller.write("x".to_slice)
            controller.flush
            sleep 1.millisecond
          end
        end

        owner = SerialPort::Readiness::Owner.new(port, port.@open_generation.get)
        descriptors = StaticArray[SerialPort::EventWait.descriptor(terminal.fd, :error)]
        wakeups = 0
        SerialPort::EventWait.poll_count(descriptors.to_slice, StaticArray[owner], 250.milliseconds, port.@readiness_slot) do
          wakeups += 1
        end
        feeding = false
        # Per 10 ms, at most a wakeup and the end of a quiet period, not a
        # wakeup per arriving byte (about 390 without the quiet periods).
        wakeups.should be <= 60
        port.close
      end
    end

    it "mixes readiness and error-only registrations in one event set" do
      IO.pipe do |data_reader, data_writer|
        IO.pipe do |error_reader, error_writer|
          data_port = PipePort.new(data_reader).tap(&.open(:read))
          error_port = PipePort.new(error_reader).tap(&.open(:read))
          set = SerialPort::EventSet.new
          set.add(data_port, :rx_ready)
          set.add(error_port, :error)

          deliver(data_writer, "a", 20.milliseconds)
          set.wait_result(2.seconds).keys.should eq([data_port])
          data_reader.read(Bytes.new(1))
          elapsed = Time.measure { set.wait_result(100.milliseconds).should be_empty }
          elapsed.should be >= 95.milliseconds

          # A hangup on the error-only port wakes the wait; poll may not
          # report it, and then the wait goes on without spinning.
          error_writer.close
          results = {} of SerialPort::Port => SerialPort::WaitStatus
          elapsed = Time.measure { results = set.wait_result(150.milliseconds) }
          if results.empty?
            elapsed.should be >= 145.milliseconds

            # Readiness still wakes the set after the error-only event.
            deliver(data_writer, "b", 30.milliseconds)
            elapsed = Time.measure do
              set.wait_result(2.seconds)[data_port].rx_ready?.should be_true
            end
            elapsed.should be < 1.second
          else
            results[error_port].hangup?.should be_true

            # The hangup persists (as on Linux), so every later wait ends at
            # once; readiness is still reported alongside it.
            data_writer.write("b".to_slice)
            data_writer.flush
            results = set.wait_result(2.seconds)
            results[error_port].hangup?.should be_true
            results[data_port].rx_ready?.should be_true
          end
          set.close
          data_port.close
          error_port.close
        end
      end
    end
  end

  describe SerialPort::Readiness do
    it "skips the wait when the owner's connection changed before it registered" do
      IO.pipe do |reader, _|
        port = TestPort.new.tap(&.open(:read))
        owner = live_owner(port)
        port.close
        target = SerialPort::Readiness::Target.new(reader.fd, :read, owner)
        Time.measure { SerialPort::Readiness.wait(target, 2.seconds) }.should be < 100.milliseconds
        # A poller built for the closed connection is not kept.
        slot_poller(port).should be_nil

        port.open(:read)
        Time.measure { SerialPort::Readiness.wait(target, 2.seconds) }.should be < 100.milliseconds
        slot_poller(port).should be_nil
        port.close
      end
    end

    it "skips a wait on several descriptors for a stale owner without polling" do
      IO.pipe do |reader, writer|
        port = TestPort.new.tap(&.open(:read))
        owner = live_owner(port)
        port.close
        targets = StaticArray[
          SerialPort::Readiness::Target.new(reader.fd, :read, owner),
          SerialPort::Readiness::Target.new(writer.fd, :write, owner),
        ]
        polls = SerialPort::Readiness.polls
        SerialPort::Readiness.wait_any(targets, 2.seconds).should be_false
        SerialPort::Readiness.polls.should eq(polls)
      end
    end

    it "does not report a polling fallback for a stale owner" do
      port = TestPort.new.tap(&.open(:read))
      owner = live_owner(port)
      port.close
      target = SerialPort::Readiness::Target.new(1_000_000, :read, owner)
      log = SerialPort::Log
      backend, level = log.backend, log.level
      output = IO::Memory.new
      begin
        log.backend = Log::IOBackend.new(output, dispatcher: :sync)
        log.level = :warn
        SerialPort::Readiness.reset_fallback_report
        polls = SerialPort::Readiness.polls
        SerialPort::Readiness.wait(target, 2.seconds).should be_false
        SerialPort::Readiness.polls.should eq(polls)
        output.to_s.should be_empty
      ensure
        log.backend = backend
        log.level = level
      end
    end

    it "polls instead when descriptors cannot be watched, logging it once" do
      # Far above any descriptor this process opens.
      target = SerialPort::Readiness::Target.new(1_000_000, :read, live_owner)
      log = SerialPort::Log
      backend, level = log.backend, log.level
      output = IO::Memory.new
      begin
        log.backend = Log::IOBackend.new(output, dispatcher: :sync)
        log.level = :warn
        SerialPort::Readiness.reset_fallback_report
        polls = SerialPort::Readiness.polls
        2.times do
          elapsed = Time.measure { SerialPort::Readiness.wait(target, 2.seconds) }
          elapsed.should be >= 5.milliseconds
          elapsed.should be < 1.second
        end
        SerialPort::Readiness.polls.should eq(polls + 2)
        output.to_s.scan(/polling every 10 ms/).size.should eq(1)
      ensure
        log.backend = backend
        log.level = level
      end
    end

    it "bounds an indefinite suspension, so readiness is polled again" do
      IO.pipe do |reader, _|
        owner = live_owner
        target = SerialPort::Readiness::Target.new(reader.fd, :read, owner)
        elapsed = Time.measure { SerialPort::Readiness.wait(target, nil) }
        elapsed.should be >= SerialPort::Readiness::MAX_SUSPENSION - 50.milliseconds
        elapsed.should be < SerialPort::Readiness::MAX_SUSPENSION + 500.milliseconds
      end
    end

    it "watches pipe descriptors with a private poller" do
      next pending!("This event loop needs a duplicate of one descriptor") unless multi_target?

      IO.pipe do |reader, writer|
        owner = live_owner
        targets = [
          SerialPort::Readiness::Target.new(reader.fd, :read, owner),
          SerialPort::Readiness::Target.new(writer.fd, :write, owner),
        ]
        SerialPort::Readiness::Poller.new.tap(&.arm(targets)).close
      end
    end

    it "reports whether an event ended the wait" do
      IO.pipe do |reader, writer|
        owner = live_owner
        target = SerialPort::Readiness::Target.new(reader.fd, :read, owner)
        SerialPort::Readiness.wait(target, 20.milliseconds).should be_false
        writer.write("a".to_slice)
        writer.flush
        SerialPort::Readiness.wait(target, 2.seconds).should be_true
        owner.port.close
        SerialPort::Readiness.wait(target, 2.seconds).should be_false
      end
    end

    it "wakes on readiness well before the timeout" do
      IO.pipe do |reader, writer|
        owner = live_owner
        deliver(writer, "a", 20.milliseconds)
        target = SerialPort::Readiness::Target.new(reader.fd, :read, owner)
        elapsed = Time.measure { SerialPort::Readiness.wait(target, 2.seconds) }
        elapsed.should be < 1.second
      end
    end

    it "watches both directions of one descriptor" do
      IO.pipe do |reader, writer|
        owner = live_owner
        LibC.fcntl(writer.fd, LibC::F_SETFL, LibC.fcntl(writer.fd, LibC::F_GETFL, 0) | LibC::O_NONBLOCK)
        targets = [
          SerialPort::Readiness::Target.new(writer.fd, :read, owner),
          SerialPort::Readiness::Target.new(writer.fd, :write, owner),
        ]
        # The writer has space, so the write direction wakes the wait at once.
        elapsed = Time.measure { SerialPort::Readiness.wait_any(targets, 2.seconds) }
        elapsed.should be < 1.second
      end
    end

    it "wakes every wait of an owner on cancel, leaving other owners waiting" do
      IO.pipe do |reader, _|
        cancelled, other = live_owner, live_owner
        cancelled_at = Atomic(Bool).new(false)
        # Each fiber reports whether an event ended its wait. A wait that ends
        # without one before the cancel waits again. The other owner stops
        # after the wait that was registered at the cancel, which shows
        # whether the cancel woke it.
        woke = Channel({SerialPort::Readiness::Owner, Bool}).new(3)
        {cancelled, cancelled, other}.each do |owner|
          spawn do
            target = SerialPort::Readiness::Target.new(reader.fd, :read, owner)
            started = Time.instant
            event = false
            loop do
              left = 10.seconds - started.elapsed
              break if event || !left.positive?

              event = SerialPort::Readiness.wait(target, left)
              break if owner == other && cancelled_at.get
            end
            woke.send({owner, event})
          end
        end
        # Cancel triggers only the waits registered by then, so it waits
        # until all three are, checking under the same lock hold.
        registered = {cancelled.port => 2, other.port => 1} of SerialPort::Port => Int32
        wait_until { SerialPort::Readiness.cancel_once_registered(cancelled.port, registered) }
        cancelled_at.set(true)
        results = Array.new(3) { woke.receive }.map do |(owner, event)|
          {owner == cancelled ? "cancelled" : "other", event}
        end
        results.tally.should eq({ {"cancelled", true} => 2, {"other", false} => 1 })
      end
    end
  end

  {% if flag?(:linux) || flag?(:solaris) %}
    describe SerialPort::Readiness::Poller, "on epoll" do
      it "closes its cancel eventfd with the poller" do
        poller = SerialPort::Readiness::Poller.new
        cancel = poller.@cancel
        LibC.fcntl(cancel, LibC::F_GETFD).should_not eq(-1)
        poller.close
        poller.@cancel.should eq(-1)
        LibC.fcntl(cancel, LibC::F_GETFD).should eq(-1)
        Errno.value.should eq(Errno::EBADF)
      end

      it "closes its cancel eventfd when collected, and never one it already closed" do
        dropped = SerialPort::Readiness::Poller.new
        cancel = dropped.@cancel
        dropped.finalize
        LibC.fcntl(cancel, LibC::F_GETFD).should eq(-1)
        dropped.@io.close

        # A descriptor that reuses the number survives a later collection.
        closed = SerialPort::Readiness::Poller.new
        closed.close
        File.open(__FILE__) do |file|
          closed.finalize
          LibC.fcntl(file.fd, LibC::F_GETFD).should_not eq(-1)
          file.read_byte.should_not be_nil
        end
      end

      it "refuses a regular file, so a wait on one polls instead" do
        File.open(__FILE__) do |file|
          target = SerialPort::Readiness::Target.new(file.fd, :read, live_owner)
          poller = SerialPort::Readiness::Poller.new
          begin
            error = expect_raises(SerialPort::OSError) { poller.arm(StaticArray[target]) }
            error.os_error_code.should eq(Errno::EPERM.value)
          ensure
            poller.close
          end

          log = SerialPort::Log
          level = log.level
          begin
            log.level = :error
            SerialPort::Readiness.wait(target, 2.seconds).should be_true
          ensure
            log.level = level
          end
        end
      end
    end
  {% end %}
{% end %}
