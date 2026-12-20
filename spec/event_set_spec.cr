require "./support/timeout_trace"

private class RegistrationSet < SerialPort::EventSet
  private def register_backend(registration) : Nil
  end
end

private class TrackedRegistrationSet < RegistrationSet
  class_getter last_created : TrackedRegistrationSet?

  def initialize
    super
    @@last_created = self
  end
end

# Exercise Windows' weighted handle capacity without Windows or serial hardware.
private class LimitedRegistrationSet < RegistrationSet
  getter native_adds = 0
  @handle_count = 0_u32

  private def native_wait_handle_count : UInt32
    @handle_count
  end

  private def native_wait_handle_limit : UInt32?
    64_u32
  end

  private def register_backend(registration) : Nil
    @native_adds += 1
    events = registration.events
    # Match libserialport's two independent handles: TX and RX/error.
    @handle_count += 1_u32 if events.tx_ready?
    @handle_count += 1_u32 if events.rx_ready? || events.error?
  end
end

private class EqualRegistrationPort < TestPort
  getter label = "same device"
  def_equals_and_hash label
end

private class ValidationCountingPort < TestPort
  getter validations = 0

  def open? : Bool
    @validations += 1
    super
  end
end

describe SerialPort::EventSet do
  it "requires a finalizer only where it owns a native allocation" do
    set = SerialPort::EventSet.new
    set.responds_to?(:finalize).should eq({{ !flag?(:unix) }})
    set.close
  end

  it "returns the scoped subclass and honors early block exits" do
    set = RegistrationSet.open { |events| events }
    set.should be_a(RegistrationSet)
    set.closed?.should be_true
    result = RegistrationSet.open { break :done }
    result.should eq(:done)
  end

  it "registers the initial port before yielding and closes only the set" do
    port = TestPort.new
    port.open
    result = TrackedRegistrationSet.open(port, :rx_ready) do |set|
      set.should be_a(TrackedRegistrationSet)
      set[port].should eq(SerialPort::Event::RxReady)
      :done
    end
    result.should eq(:done)
    TrackedRegistrationSet.last_created.should_not(be_nil).closed?.should be_true
    port.open?.should be_true
    port.close
  end

  it "closes the registered set on early exit or exception without closing the port" do
    port = TestPort.new
    port.open
    result = TrackedRegistrationSet.open(port, :rx_ready) { break :done }
    result.should eq(:done)
    TrackedRegistrationSet.last_created.should_not(be_nil).closed?.should be_true

    expect_raises(Exception, "cancel") do
      TrackedRegistrationSet.open(port, :rx_ready) { raise "cancel" }
    end
    TrackedRegistrationSet.last_created.should_not(be_nil).closed?.should be_true
    port.open?.should be_true
    port.close
  end

  it "closes the scoped set without yielding if initial registration fails" do
    port = TestPort.new
    previous = TrackedRegistrationSet.last_created
    expect_raises(SerialPort::ClosedError) do
      TrackedRegistrationSet.open(port, :rx_ready) { fail "Unexpected yield" }
    end
    set = TrackedRegistrationSet.last_created.should_not(be_nil)
    set.should_not be(previous)
    set.closed?.should be_true
  end

  it "counts Windows RX and error events as one native handle and TX as another" do
    ports = Array.new(65) { TestPort.new.tap(&.open) }
    LimitedRegistrationSet.open do |set|
      62.times { |index| set.add(ports[index], :rx_ready) }
      set.add(ports[62], SerialPort::Event::RxReady | SerialPort::Event::Error)

      expect_raises(ArgumentError, "Event set exceeds native wait handle limit") do
        set.add(ports[63], SerialPort::Event::RxReady | SerialPort::Event::TxReady | SerialPort::Event::Error)
      end
      set.closed?.should be_false
      set.size.should eq(63)
      set.native_adds.should eq(63)
      set.events_for(ports[63]).should be_nil

      set.add(ports[63], :tx_ready)
      set.size.should eq(64)
      set.native_adds.should eq(64)
      expect_raises(ArgumentError, "Event set exceeds native wait handle limit") do
        set.add(ports[64], :error)
      end
      set.closed?.should be_false
      set.size.should eq(64)
      set.native_adds.should eq(64)
    end
  ensure
    ports.try(&.each(&.close))
  end

  it "accepts two native handles at the exact Windows capacity boundary" do
    ports = Array.new(33) { TestPort.new.tap(&.open) }
    LimitedRegistrationSet.open do |set|
      mask = SerialPort::Event::TxReady | SerialPort::Event::Error
      32.times { |index| set.add(ports[index], mask) }
      set.size.should eq(32)
      set.native_adds.should eq(32)
      expect_raises(ArgumentError, "Event set exceeds native wait handle limit") do
        set.add(ports[32], :rx_ready)
      end
      set.size.should eq(32)
      set.native_adds.should eq(32)
    end
  ensure
    ports.try(&.each(&.close))
  end

  it "rejects incompatible events without changing registrations or closing the set" do
    first, second = TestPort.new, TestPort.new
    first.open(:read)
    second.open(:write)
    RegistrationSet.open do |set|
      expect_raises(SerialPort::InvalidStateError) { set.add(first, :tx_ready) }
      expect_raises(SerialPort::InvalidStateError) { set.add(first, SerialPort::Event.flags(RxReady, TxReady)) }
      set.add(first, :rx_ready)
      expect_raises(SerialPort::InvalidStateError) { set.add(second, :rx_ready) }
      set.closed?.should be_false
      set.size.should eq(1)
      set.events_for(second).should be_nil
      set.add(second, :error)
      set.size.should eq(2)
    end
  ensure
    first.try(&.close)
    second.try(&.close)
  end

  it "exposes registered ports and event masks and supports chained additions" do
    first, second, missing = TestPort.new, TestPort.new, TestPort.new
    first.open
    second.open
    mask = SerialPort::Event::RxReady | SerialPort::Event::Error
    RegistrationSet.open do |set|
      set.empty?.should be_true
      set.size.should eq(0)
      set.includes?(first).should be_false
      set.events_for(first).should be_nil
      set[first]?.should be_nil
      expect_raises(KeyError) { set[first] }

      set.add(first, mask).add(second, :tx_ready).should be(set)
      set.size.should eq(2)
      set.empty?.should be_false
      set.includes?(first).should be_true
      set.includes?(second).should be_true
      set.includes?(missing).should be_false
      set.events_for(first).should eq(mask)
      set.events_for(second).should eq(SerialPort::Event::TxReady)
      set.events_for(missing).should be_nil
      set[first].should eq(mask)
      set[first]?.should eq(mask)
      set[second].should eq(SerialPort::Event::TxReady)
      set[missing]?.should be_nil
      expect_raises(KeyError) { set[missing] }

      expect_raises(ArgumentError) { set.add(first, :tx_ready) }
      set.events_for(first).should eq(mask)
      set.size.should eq(2)

      set.close
      set.size.should eq(0)
      set.empty?.should be_true
      set.includes?(first).should be_false
      set.events_for(first).should be_nil
      set[first]?.should be_nil
      expect_raises(KeyError) { set[first] }
    end
    first.close
    second.close
  end

  it "fetches the registered mask without invoking the fallback" do
    port = TestPort.new
    port.open
    RegistrationSet.open do |set|
      set.add(port, :rx_ready)
      set.fetch(port) { fail "Unexpected fallback" }.should eq(SerialPort::Event::RxReady)
    end
    port.close
  end

  it "fetches the registered mask or the eager default" do
    registered, missing = TestPort.new, TestPort.new
    registered.open
    RegistrationSet.open do |set|
      typeof(set.fetch(missing, :none)).should eq(SerialPort::Event)
      set.fetch(missing, :none).should eq(SerialPort::Event::None)
      set.fetch(missing, default: :none).should eq(SerialPort::Event::None)
      typeof(set.fetch(missing, default: :none)).should eq(SerialPort::Event)
      set.add(registered, :rx_ready)
      set.fetch(registered, default: :none).should eq(SerialPort::Event::RxReady)
      set.fetch(registered, :tx_ready).should eq(SerialPort::Event::RxReady)
      set.fetch(missing, SerialPort::Event::Error).should eq(SerialPort::Event::Error)
      set.close
      set.fetch(registered, :tx_ready).should eq(SerialPort::Event::TxReady)
      set.fetch(registered, default: :none).should eq(SerialPort::Event::None)
    end
    registered.close
  end

  it "fetches with an optional event default" do
    registered, missing = TestPort.new, TestPort.new
    registered.open
    [nil, SerialPort::Event::Error].each do |default|
      RegistrationSet.open do |set|
        set.add(registered, :rx_ready)
        typeof(set.fetch(missing, default)).should eq(SerialPort::Event?)
        set.fetch(registered, default).should eq(SerialPort::Event::RxReady)
        set.fetch(missing, default).should eq(default)
        set.close
        set.fetch(registered, default).should eq(default)
      end
    end
    registered.close
  end

  it "supports nil and arbitrary eager fallbacks without changing event auto-casting" do
    registered, missing = TestPort.new, TestPort.new
    registered.open
    RegistrationSet.open do |set|
      set.add(registered, :rx_ready)
      set.fetch(registered, nil).should eq(SerialPort::Event::RxReady)
      set.fetch(missing, nil).should be_nil
      set.fetch(missing, :none).should eq(SerialPort::Event::None)
      typeof(set.fetch(missing, fallback: :none)).should eq(SerialPort::Event | Symbol)
      set.fetch(missing, fallback: :none).should eq(:none)
      set.fetch(registered, fallback: :none).should eq(SerialPort::Event::RxReady)
      set.fetch(registered, fallback: false).should eq(SerialPort::Event::RxReady)
      set.fetch(missing, fallback: false).should be_false
      set.close
      set.fetch(registered, fallback: :none).should eq(:none)
      fallback = ["missing"]
      set.fetch(registered, fallback: fallback).as(Array(String)).should be(fallback)
    end
    registered.close
  end

  it "rejects stale connections before returning an arbitrary fallback" do
    port = TestPort.new
    port.open
    RegistrationSet.open do |set|
      set.add(port, :rx_ready)
      port.close
      expect_raises(SerialPort::ClosedError) { set.fetch(port, fallback: false) }
      set.closed?.should be_true
    end
  end

  it "rejects a stale set instead of returning the eager default or a match" do
    [true, false].each do |matching|
      [:positional, :named, :fallback, :optional_nil, :optional_mask].each do |kind|
        first, stale, missing = TestPort.new, TestPort.new, TestPort.new
        first.open
        stale.open
        RegistrationSet.open do |set|
          set.add(first, :rx_ready).add(stale, :tx_ready)
          stale.close
          requested = matching ? first : missing
          default = kind == :optional_mask ? SerialPort::Event::Error : nil
          expect_raises(SerialPort::ClosedError) do
            case kind
            when :positional
              set.fetch(requested, :none)
            when :named
              set.fetch(requested, default: :none)
            when :fallback
              set.fetch(requested, fallback: :none)
            else
              set.fetch(requested, default)
            end
          end
          set.closed?.should be_true
        end
        first.close
      end
    end
  end

  it "yields the missing port to a lazy fallback and returns its result" do
    registered, missing = TestPort.new, TestPort.new
    registered.open
    RegistrationSet.open do |set|
      set.fetch(missing) { SerialPort::Event::None }.should eq(SerialPort::Event::None)
      set.add(registered, :rx_ready)
      set.fetch(missing) do |port|
        port.should be(missing)
        false
      end.should be_false
      set.fetch(missing) { break :done }.should eq(:done)
      set.size.should eq(1)
      set.close
      set.fetch(registered) { nil }.should be_nil
    end
    registered.close
  end

  it "raises on a stale set before invoking the fetch fallback or returning a match" do
    [true, false].each do |matching|
      first, stale, missing = TestPort.new, TestPort.new, TestPort.new
      first.open
      stale.open
      RegistrationSet.open do |set|
        set.add(first, :rx_ready).add(stale, :tx_ready)
        stale.close
        expect_raises(SerialPort::ClosedError) do
          set.fetch(matching ? first : missing) { fail "Unexpected fallback" }
        end
        set.closed?.should be_true
      end
      first.close
    end
  end

  it "requires all requested events for the same registered port" do
    port = TestPort.new
    port.open
    RegistrationSet.open do |set|
      mask = SerialPort::Event.flags(RxReady, Error)
      set.includes?(port, mask).should be_false
      set.add(port, mask)
      set.includes?(port, :rx_ready).should be_true
      set.includes?(port, mask).should be_true
      set.includes?(port, :tx_ready).should be_false
      set.includes?(port, SerialPort::Event.flags(RxReady, TxReady)).should be_false
      expect_raises(ArgumentError) { set.includes?(port, :none) }
      expect_raises(ArgumentError) { set.includes?(port, SerialPort::Event.new(8)) }
      port.close
      expect_raises(SerialPort::ClosedError) { set.includes?(port, :rx_ready) }
      set.closed?.should be_true
      set.includes?(port, mask).should be_false
    end
  end

  it "validates the requested mask and every registration even on missing-port queries" do
    first, stale, missing = TestPort.new, TestPort.new, TestPort.new
    first.open
    stale.open
    RegistrationSet.open do |set|
      set.add(first, :rx_ready).add(stale, :tx_ready)
      set.includes?(missing, :rx_ready).should be_false
      stale.close
      expect_raises(ArgumentError) { set.includes?(missing, :none) }
      set.closed?.should be_false
      expect_raises(SerialPort::ClosedError) { set.includes?(missing, :rx_ready) }
      set.closed?.should be_true
      set.includes?(missing, :rx_ready).should be_false
      expect_raises(ArgumentError) { set.includes?(missing, :none) }
    end
    first.close
  end

  it "invalidates stale registrations even when an earlier match exists" do
    {% for method in %w[size empty? includes? events_for []? []] %}
      first, second = TestPort.new, TestPort.new
      first.open
      second.open
      RegistrationSet.open do |set|
        set.add(first, :rx_ready)
        set.add(second, :tx_ready)
        second.close
        second.open
        expect_raises(SerialPort::ClosedError) do
          {% if %w[includes? events_for []? []].includes?(method) %}
            set.{{ method.id }}(first)
          {% else %}
            set.{{ method.id }}
          {% end %}
        end
        set.closed?.should be_true
        set.empty?.should be_true
      end
      first.close
      second.close
    {% end %}
  end

  it "invalidates stale registrations even when the requested port is absent" do
    {% for method in %w[includes? events_for []? [] add] %}
      registered, missing = TestPort.new, TestPort.new
      registered.open
      missing.open
      RegistrationSet.open do |set|
        set.add(registered, :rx_ready)
        registered.close
        expect_raises(SerialPort::ClosedError) do
          {% if method == "add" %}
            set.add(missing, :tx_ready)
          {% else %}
            set.{{ method.id }}(missing)
          {% end %}
        end
        set.closed?.should be_true
        set.empty?.should be_true
      end
      missing.close
    {% end %}
  end

  it "iterates registrations in insertion order, not readiness results" do
    first, second = TestPort.new, TestPort.new
    first.open
    second.open
    mask = SerialPort::Event::RxReady | SerialPort::Event::Error
    RegistrationSet.open do |set|
      visited = [] of {SerialPort::Port, SerialPort::Event}
      set.each_registration { |port, events| visited << {port, events} }
      visited.should be_empty

      set.add(first, mask).add(second, :tx_ready)
      set.each_registration { |port, events| visited << {port, events} }
      visited.should eq([{first, mask}, {second, SerialPort::Event::TxReady}])

      set.close
      visited.clear
      set.each_registration { |port, events| visited << {port, events} }
      visited.should be_empty
    end
    first.close
    second.close
  end

  it "iterates ports in registration order and yields nothing on closed or empty sets" do
    first, second = TestPort.new, TestPort.new
    first.open
    second.open
    RegistrationSet.open do |set|
      visited = [] of SerialPort::Port
      set.each_port { |port| visited << port }
      visited.should be_empty
      set.add(first, :rx_ready).add(second, :tx_ready)
      set.each_port { |port| visited << port }
      visited.should eq([first, second])
      set.close
      set.each_port { fail "Unexpected yield" }
    end
    first.close
    second.close
  end

  it "returns independent port snapshots in insertion order without copying descriptors" do
    first, second, third = TestPort.new, TestPort.new, TestPort.new
    [first, second, third].each(&.open)
    RegistrationSet.open do |set|
      set.ports.should be_empty
      set.add(first, :rx_ready).add(second, :tx_ready)
      snapshot = set.ports
      snapshot[0].should be(first)
      snapshot[1].should be(second)
      snapshot.size.should eq(2)
      snapshot.clear
      set.ports.should eq([first, second])

      snapshot = set.ports
      set.add(third, :rx_ready)
      set.ports.should eq([first, second, third])
      snapshot.should eq([first, second])
      set.close
      set.ports.should be_empty
      snapshot.should eq([first, second])
    end
    [first, second, third].each(&.close)
  end

  it "validates each registration exactly once per snapshot, even for excluded ports" do
    first, second = ValidationCountingPort.new, ValidationCountingPort.new
    [first, second].each(&.open)
    RegistrationSet.open do |set|
      set.add(first, :rx_ready).add(second, :tx_ready)

      before = {first.validations, second.validations}
      set.ports.should eq([first, second])
      {first.validations, second.validations}.should eq({before[0] + 1, before[1] + 1})

      before = {first.validations, second.validations}
      filtered = set.ports(:rx_ready)
      filtered.should eq([first])
      {first.validations, second.validations}.should eq({before[0] + 1, before[1] + 1})

      before = {first.validations, second.validations}
      snapshot = set.to_h
      snapshot[first].should eq(SerialPort::Event::RxReady)
      snapshot[second].should eq(SerialPort::Event::TxReady)
      {first.validations, second.validations}.should eq({before[0] + 1, before[1] + 1})

      before = {first.validations, second.validations}
      set.close
      set.ports.should be_empty
      set.ports(:rx_ready).should be_empty
      set.to_h.should be_empty
      {first.validations, second.validations}.should eq(before)
      filtered[0].should be(first)
      snapshot[second].should eq(SerialPort::Event::TxReady)
    end
    [first, second].each(&.close)
  end

  it "collects filtered port snapshots with the same semantics as iteration" do
    first, second, third = TestPort.new, TestPort.new, TestPort.new
    [first, second, third].each(&.open)
    combined = SerialPort::Event.flags(RxReady, Error)
    RegistrationSet.open do |set|
      set.ports(:rx_ready).should be_empty
      set.add(first, combined).add(second, :rx_ready).add(third, :tx_ready)
      visited = [] of SerialPort::Port
      set.each_port(combined) { |port| visited << port }
      set.ports(combined).should eq(visited)
      set.ports(combined).should eq([first])
      set.ports(:rx_ready).should eq([first, second])
      set.ports(:tx_ready).should eq([third])
      expect_raises(ArgumentError) { set.ports(:none) }
      set.close
      set.ports(combined).should be_empty
      expect_raises(ArgumentError) { set.ports(SerialPort::Event.new(8)) }
    end
    [first, second, third].each(&.close)
  end

  it "checks all registrations for stale connections before returning port snapshots" do
    [true, false].each do |filtered|
      first, stale = TestPort.new, TestPort.new
      first.open
      stale.open
      RegistrationSet.open do |set|
        set.add(first, :rx_ready).add(stale, :tx_ready)
        stale.close
        stale.open
        expect_raises(SerialPort::ClosedError) do
          filtered ? set.ports(:rx_ready) : set.ports
        end
        set.closed?.should be_true
        set.ports.should be_empty
      end
      first.close
      stale.close
    end
  end

  it "copies registration mappings in order and preserves object identity despite value equality" do
    first, second, missing = EqualRegistrationPort.new, EqualRegistrationPort.new, EqualRegistrationPort.new
    [first, second, missing].each(&.open)
    first.should eq(second)
    first.same?(second).should be_false
    RegistrationSet.open do |set|
      set.to_h.should be_empty
      set.add(first, :rx_ready).add(second, :tx_ready)
      snapshot = set.to_h
      snapshot.compare_by_identity?.should be_true
      snapshot.size.should eq(2)
      snapshot.keys[0].should be(first)
      snapshot.keys[1].should be(second)
      snapshot[first].should eq(SerialPort::Event::RxReady)
      snapshot[second].should eq(SerialPort::Event::TxReady)
      snapshot[missing]?.should be_nil

      snapshot.delete(first)
      snapshot[second] = SerialPort::Event::Error
      set[first].should eq(SerialPort::Event::RxReady)
      set[second].should eq(SerialPort::Event::TxReady)

      snapshot = set.to_h
      set.add(missing, :error)
      snapshot.size.should eq(2)
      snapshot[missing]?.should be_nil
      set.close
      set.to_h.should be_empty
      snapshot[first].should eq(SerialPort::Event::RxReady)
      snapshot[second].should eq(SerialPort::Event::TxReady)
    end
    [first, second, missing].each(&.close)
  end

  it "rejects a stale set before returning a registration mapping" do
    first, stale = TestPort.new, TestPort.new
    first.open
    stale.open
    RegistrationSet.open do |set|
      set.add(first, :rx_ready).add(stale, :tx_ready)
      stale.close
      stale.open
      expect_raises(SerialPort::ClosedError) { set.to_h }
      set.closed?.should be_true
      set.to_h.should be_empty
    end
    first.close
    stale.close
  end

  it "does not visit ports added during iteration and stops when the set closes" do
    first, second = TestPort.new, TestPort.new
    first.open
    second.open
    RegistrationSet.open do |set|
      visited = [] of SerialPort::Port
      set.add(first, :rx_ready)
      set.each_port do |port|
        visited << port
        set.add(second, :tx_ready)
      end
      visited.should eq([first])
      visited.clear
      set.each_port do |port|
        visited << port
        set.close
      end
      visited.should eq([first])
    end
    first.close
    second.close
  end

  it "checks all connections before yielding ports" do
    first, stale = TestPort.new, TestPort.new
    first.open
    stale.open
    RegistrationSet.open do |set|
      set.add(first, :rx_ready).add(stale, :tx_ready)
      stale.close
      expect_raises(SerialPort::ClosedError) { set.each_port { fail "Unexpected yield" } }
      set.closed?.should be_true
    end
    first.close
  end

  it "does not close the set or mask block errors when port iteration exits early" do
    port = TestPort.new
    port.open
    RegistrationSet.open do |set|
      set.add(port, :rx_ready)
      set.each_port { break }
      set.includes?(port).should be_true
      expect_raises(Exception, "cancel") do
        set.each_port { raise "cancel" }
      end
      set.includes?(port).should be_true
    end
    port.close
  end

  it "filters ports by all requested registration flags in insertion order" do
    first, second, third = TestPort.new, TestPort.new, TestPort.new
    [first, second, third].each(&.open)
    RegistrationSet.open do |set|
      mask = SerialPort::Event.flags(RxReady, Error)
      set.each_port(:rx_ready) { fail "Unexpected yield" }
      set.add(first, mask).add(second, :rx_ready).add(third, mask)
      visited = [] of SerialPort::Port
      set.each_port(mask) { |port| visited << port }
      visited.should eq([first, third])
      visited.clear
      set.each_port(:rx_ready) { |port| visited << port }
      visited.should eq([first, second, third])
      set.each_port(:tx_ready) { fail "Unexpected yield" }
      set.close
      set.each_port(mask) { fail "Unexpected yield" }
    end
    [first, second, third].each(&.close)
  end

  it "rejects empty or invalid filters even on empty and closed sets" do
    RegistrationSet.open do |set|
      expect_raises(ArgumentError) { set.each_port(:none) { fail "Unexpected yield" } }
      expect_raises(ArgumentError) { set.each_port(SerialPort::Event.new(8)) { fail "Unexpected yield" } }
      set.close
      expect_raises(ArgumentError) { set.each_port(:none) { fail "Unexpected yield" } }
    end
  end

  it "does not visit matching ports added during filtered iteration and stops on close" do
    first, second, added = TestPort.new, TestPort.new, TestPort.new
    [first, second, added].each(&.open)
    RegistrationSet.open do |set|
      set.add(first, :rx_ready).add(second, :tx_ready)
      visited = [] of SerialPort::Port
      set.each_port(:rx_ready) do |port|
        visited << port
        set.add(added, :rx_ready)
      end
      visited.should eq([first])
      visited.clear
      set.each_port(:rx_ready) do |port|
        visited << port
        set.close
      end
      visited.should eq([first])
    end
    [first, second, added].each(&.close)
  end

  it "checks filtered-out registrations before yielding and after callbacks" do
    [true, false].each do |stale_before_iteration|
      first, second = TestPort.new, TestPort.new
      first.open
      second.open
      RegistrationSet.open do |set|
        set.add(first, :tx_ready).add(second, :rx_ready)
        visited = [] of SerialPort::Port
        first.close if stale_before_iteration
        expect_raises(SerialPort::ClosedError) do
          set.each_port(:rx_ready) do |port|
            visited << port
            first.close
          end
        end
        if stale_before_iteration
          visited.should be_empty
        else
          visited.should eq([second])
        end
        set.closed?.should be_true
      end
      second.close
    end
  end

  it "checks all registrations before yielding any port" do
    first, second = TestPort.new, TestPort.new
    first.open
    second.open
    RegistrationSet.open do |set|
      set.add(first, :rx_ready).add(second, :rx_ready)
      second.close
      second.open
      visited = 0
      expect_raises(SerialPort::ClosedError) do
        set.each_registration { visited += 1 }
      end
      visited.should eq(0)
      set.closed?.should be_true
    end
    first.close
    second.close
  end

  it "does not visit registrations added during iteration and stops on close" do
    first, second = TestPort.new, TestPort.new
    first.open
    second.open
    RegistrationSet.open do |set|
      set.add(first, :rx_ready)
      visited = [] of SerialPort::Port
      set.each_registration do |port, _|
        visited << port
        set.add(second, :tx_ready)
      end
      visited.should eq([first])

      visited.clear
      set.each_registration do |port, _|
        visited << port
        set.close
      end
      visited.should eq([first])
    end
    first.close
    second.close
  end

  it "does not yield a connection invalidated during iteration" do
    first, second = TestPort.new, TestPort.new
    first.open
    second.open
    RegistrationSet.open do |set|
      set.add(first, :rx_ready).add(second, :rx_ready)
      visited = [] of SerialPort::Port
      expect_raises(SerialPort::ClosedError) do
        set.each_registration do |port, _|
          visited << port
          second.close
        end
      end
      visited.should eq([first])
      set.closed?.should be_true
    end
    first.close
  end

  it "detects a previously visited port reopened by the last callback" do
    first, last = TestPort.new, TestPort.new
    first.open
    last.open
    RegistrationSet.open do |set|
      set.add(first, :rx_ready).add(last, :tx_ready)
      expect_raises(SerialPort::ClosedError) do
        set.each_registration do |port, _|
          if port.same?(last)
            first.close
            first.open
          end
        end
      end
      set.closed?.should be_true
    end
    first.close
    last.close
  end

  it "checks registrations again after the last callback returns" do
    port = TestPort.new
    port.open
    RegistrationSet.open do |set|
      set.add(port, :rx_ready)
      expect_raises(SerialPort::ClosedError) { set.each_registration { port.close } }
      set.closed?.should be_true
    end
  end

  it "retains registrations after an early exit or block error" do
    port = TestPort.new
    port.open
    RegistrationSet.open do |set|
      set.add(port, :rx_ready)
      set.each_registration { break }
      set.includes?(port).should be_true
      expect_raises(Exception, "cancel") do
        set.each_registration { raise "cancel" }
      end
      set.includes?(port).should be_true
    end
    port.close
  end

  it "inspects registration count and closed state without accessing ports" do
    port = TestPort.new
    port.open(:read_write)
    RegistrationSet.open do |set|
      set.inspect.should end_with(" registrations=0 closed=false>")
      set.add(port, :rx_ready)
      set.inspect.should end_with(" registrations=1 closed=false>")
      set.to_s.should eq(set.inspect)
      port.finalize
      set.inspect.should end_with(" registrations=1 closed=false>")
      set.to_s.should eq(set.inspect)
      expect_raises(SerialPort::ClosedError) { set.wait(1.millisecond) }
      set.inspect.should end_with(" registrations=0 closed=true>")
      set.to_s.should eq(set.inspect)
    end
  end

  it "rejects a retired port consistently across wait APIs" do
    port = TestPort.new
    port.finalize
    expect_raises(SerialPort::ClosedError) { port.wait(:rx_ready, 1.millisecond) }
    SerialPort::EventSet.open do |set|
      expect_raises(SerialPort::ClosedError) { set.add(port, :rx_ready) }
    end
  end

  it "invalidates registrations after a failed close" do
    port = DisconnectedPort.new("test")
    port.open(:read_write)
    RegistrationSet.open do |set|
      set.add(port, :rx_ready)
      expect_raises(SerialPort::OSError) { port.close }
      expect_raises(SerialPort::ClosedError) { set.wait(1.millisecond) }
      set.closed?.should be_true
    end
  end

  it "checks every generation before rejecting a duplicate registration" do
    first, second = TestPort.new, TestPort.new
    first.open(:read_write)
    second.open(:read_write)
    RegistrationSet.open do |set|
      set.add(first, :rx_ready)
      set.add(second, :tx_ready)
      expect_raises(ArgumentError) { set.add(first, :tx_ready) }
      second.close
      expect_raises(SerialPort::ClosedError) { set.add(first, :tx_ready) }
      set.closed?.should be_true
    end
    first.close
  end

  it "invalidates the entire set when any registered port closes" do
    first, second = TestPort.new, TestPort.new
    first.open(:read_write)
    second.open(:read_write)
    RegistrationSet.open do |set|
      set.add(first, :rx_ready)
      set.add(second, :tx_ready)
      second.close
      expect_raises(SerialPort::ClosedError) { set.wait(1.millisecond) }
      set.closed?.should be_true
    end
    first.close
  end

  it "rejects empty waits, closed ports, invalid masks and double ownership" do
    port = TestPort.new
    set = SerialPort::EventSet.new
    begin
      expect_raises(ArgumentError) { set.wait(1.millisecond) }
      expect_raises(ArgumentError) { set.add(port, :none) }
      expect_raises(SerialPort::ClosedError) { set.add(port, :rx_ready) }
      error = expect_raises(SerialPort::UnsupportedOperationError) { set.dup }
      error.should be_a(SerialPort::Error)
      error.should_not be_a(SerialPort::NativeError)
      set.closed?.should be_false
    ensure
      set.close
    end
    set.close
    expect_raises(SerialPort::ClosedError) { set.wait(1.millisecond) }
    expect_raises(SerialPort::ClosedError) { set.add(port, :rx_ready) }
  end

  it "closes a scoped set when its block raises" do
    opened = nil
    expect_raises(Exception, "cancel") do
      SerialPort::EventSet.open do |set|
        opened = set
        raise "cancel"
      end
    end
    opened.should_not(be_nil).closed?.should be_true
  end

  it "releases the native set on registration failure" do
    port = TestPort.new
    port.open(:read_write)
    set = SerialPort::EventSet.new
    # The native library rejects a null port even though the test double is open.
    expect_raises(SerialPort::InvalidArgumentError) { set.add(port, :rx_ready) }
    set.closed?.should be_true
    set.empty?.should be_true
    set.includes?(port).should be_false
    set.events_for(port).should be_nil
    set.close
  end
end

{% if flag?(:unix) %}
  private class StorageEventSet < SerialPort::EventSet
    def descriptor_storage
      @descriptors
    end

    def registration_storage
      @registrations
    end
  end

  # Supply pipe descriptors through the same borrowed-handle path as real ports.
  private class PipeEventPort < TestPort
    getter handle_queries = 0

    def initialize(@fd : Int32)
      super()
    end

    private def native_get_handle(result : Handle*) : SerialPort::ReturnCode
      @handle_queries += 1
      result.value = @fd
      SerialPort::ReturnCode::Ok
    end
  end

  private class EqualPipeEventPort < PipeEventPort
    getter label = "same device"
    def_equals_and_hash label
  end

  private class CallbackResults < Hash(SerialPort::Port, SerialPort::WaitStatus)
    property after_clear : Proc(Nil)?
    property after_insert : Proc(Nil)?

    def clear
      super.tap { after_clear.try(&.call) }
    end

    def []=(key : SerialPort::Port, value : SerialPort::WaitStatus)
      super.tap { after_insert.try(&.call) }
    end
  end

  private class ReentrantPipeEventPort < PipeEventPort
    property before_handle : Proc(Nil)?

    def handle : Handle
      callback, @before_handle = @before_handle, nil
      callback.try(&.call)
      super
    end
  end

  describe SerialPort::EventSet do
    it "does not allow nested registrations or waits to observe an unfinished registration" do
      IO.pipe do |first, _|
        IO.pipe do |second, second_writer|
          a = ReentrantPipeEventPort.new(first.fd).tap(&.open(:read))
          b = PipeEventPort.new(second.fd).tap(&.open(:read))
          SerialPort::EventSet.open do |set|
            a.before_handle = -> do
              set.empty?.should be_true
              expect_raises(SerialPort::InvalidStateError) { set.add(a, :rx_ready) }
              expect_raises(SerialPort::InvalidStateError) { set.add(b, :rx_ready) }
              expect_raises(SerialPort::InvalidStateError) { set.wait_result(1.millisecond) }
              nil
            end
            set.add(a, :rx_ready).add(b, :rx_ready)
            set.ports.should eq([a, b])
            second_writer.write_byte(2_u8)
            second_writer.flush
            result = set.wait_result(1.second)
            result.size.should eq(1)
            result.has_key?(a).should be_false
            result[b].rx_ready?.should be_true
          end
          a.close
          b.close
        end
      end
    end

    it "does not revive a set closed during handle acquisition" do
      IO.pipe do |reader, _|
        port = ReentrantPipeEventPort.new(reader.fd).tap(&.open(:read))
        SerialPort::EventSet.open do |set|
          port.before_handle = -> { set.close }
          expect_raises(SerialPort::ClosedError) { set.add(port, :rx_ready) }
          set.closed?.should be_true
          set.empty?.should be_true
        end
        port.close
      end
    end

    it "rejects a connection replaced during handle acquisition" do
      IO.pipe do |reader, _|
        port = ReentrantPipeEventPort.new(reader.fd).tap(&.open(:read))
        SerialPort::EventSet.open do |set|
          port.before_handle = -> do
            port.close
            port.open(:read)
            nil
          end
          expect_raises(SerialPort::ClosedError) { set.add(port, :rx_ready) }
          set.closed?.should be_true
          set.empty?.should be_true
        end
        port.close
      end
    end

    it "closes the set if a reentrant registration failure propagates from handle acquisition" do
      IO.pipe do |reader, _|
        port = ReentrantPipeEventPort.new(reader.fd).tap(&.open(:read))
        other = PipeEventPort.new(reader.fd).tap(&.open(:read))
        SerialPort::EventSet.open do |set|
          port.before_handle = -> do
            set.add(other, :rx_ready)
            nil
          end
          expect_raises(SerialPort::InvalidStateError) { set.add(port, :rx_ready) }
          set.closed?.should be_true
          set.empty?.should be_true
        end
        port.close
        other.close
      end
    end

    it "detects a set closed by the destination before polling or during insertion" do
      IO.pipe do |_, writer|
        port = PipeEventPort.new(writer.fd).tap(&.open(:write))
        SerialPort::EventSet.open(port, :tx_ready) do |set|
          results = CallbackResults.new.compare_by_identity
          results[port] = SerialPort::WaitStatus::TxReady
          results.after_clear = -> { set.close }
          expect_raises(SerialPort::ClosedError) { set.wait_result_into(results, 5.milliseconds) }
          results.should be_empty
        end
        SerialPort::EventSet.open(port, :tx_ready) do |set|
          results = CallbackResults.new.compare_by_identity
          results.after_insert = -> { set.close }
          expect_raises(SerialPort::ClosedError) { set.wait_result_into(results, 1.second) }
          results.should be_empty
        end
        port.close
      end
    end

    it "rejects a connection replaced while clearing the result hash before polling" do
      IO.pipe do |_, writer|
        port = PipeEventPort.new(writer.fd).tap(&.open(:write))
        SerialPort::EventSet.open(port, :tx_ready) do |set|
          results = CallbackResults.new.compare_by_identity
          results[port] = SerialPort::WaitStatus::TxReady
          results.after_clear = -> { port.close; port.open(:write); nil }
          expect_raises(SerialPort::ClosedError) { set.wait_result_into(results, 5.milliseconds) }
          set.closed?.should be_true
          results.should be_empty
        end
        port.close
      end
    end

    it "rejects nested waits during insertion and allows the next wait after failure" do
      IO.pipe do |_, writer|
        port = PipeEventPort.new(writer.fd).tap(&.open(:write))
        SerialPort::EventSet.open(port, :tx_ready) do |set|
          results = CallbackResults.new.compare_by_identity
          results.after_insert = -> { set.wait(5.milliseconds) }
          expect_raises(SerialPort::InvalidStateError) { set.wait_result_into(results, 1.second) }
          results.should be_empty
          set.wait_result(1.second)[port].tx_ready?.should be_true
        end
        port.close
      end
    end

    it "does not clear empty storage again on consecutive timeouts" do
      IO.pipe do |reader, _|
        port = PipeEventPort.new(reader.fd).tap(&.open(:read))
        SerialPort::EventSet.open(port, :rx_ready) do |set|
          results = CallbackResults.new.compare_by_identity
          results[port] = SerialPort::WaitStatus::RxReady
          clears = 0
          results.after_clear = -> { clears += 1; nil }
          2.times { set.wait_result_into(results, 5.milliseconds).should be_empty }
          clears.should eq(1)
        end
        port.close
      end
    end

    it "reuses identity-keyed readiness storage and clears previous observations on timeout" do
      IO.pipe do |reader, writer|
        port = PipeEventPort.new(reader.fd).tap(&.open(:read))
        SerialPort::EventSet.open(port, :rx_ready) do |set|
          results = Hash(SerialPort::Port, SerialPort::WaitStatus).new
          expect_raises(ArgumentError, "identity") { set.wait_result_into(results, 1.millisecond) }
          results.compare_by_identity
          writer.write_byte(1_u8)
          writer.flush
          set.wait_result_into(results, 1.second).should be(results)
          results[port].rx_ready?.should be_true
          expect_raises(ArgumentError) { set.wait_result_into(results, Time::Span::ZERO) }
          results[port].rx_ready?.should be_true
          reader.read_byte.should eq(1_u8)
          set.wait_result_into(results, 5.milliseconds).should be_empty
          results.should be_empty
        end
        port.close
      end
    end

    it "never publishes partial readiness when a later descriptor is invalid" do
      IO.pipe do |_, writer|
        port = PipeEventPort.new(writer.fd).tap(&.open(:write))
        invalid = PipeEventPort.new(Int32::MAX).tap(&.open(:read))
        SerialPort::EventSet.open(port, :tx_ready) do |set|
          results = set.wait_result(1.second)
          results.size.should eq(1)
          set.add(invalid, :rx_ready)
          expect_raises(SerialPort::OSError) { set.wait_result_into(results, 1.second) }
          results.should be_empty
        end
        port.close
        invalid.close
      end
    end

    it "returns independent readiness snapshots in registration order using identity keys" do
      IO.pipe do |first, first_writer|
        IO.pipe do |second, second_writer|
          ports = [first, second].map { |io| EqualPipeEventPort.new(io.fd).tap(&.open(:read)) }
          ports[0].should eq(ports[1])
          SerialPort::EventSet.open do |set|
            ports.each { |port| set.add(port, :rx_ready) }
            set.wait_result(5.milliseconds).should be_empty

            second_writer.write_byte(2_u8)
            second_writer.flush
            result = set.wait_result(1.second)
            result.size.should eq(1)
            result.has_key?(ports[0]).should be_false
            result[ports[1]].rx_ready?.should be_true

            first_writer.write_byte(1_u8)
            first_writer.flush
            both = set.wait_result(1.second)
            both.keys[0].should be(ports[0])
            both.keys[1].should be(ports[1])
            first.read_byte.should eq(1_u8)
            second.read_byte.should eq(2_u8)
            set.wait_result(5.milliseconds).should be_empty
            result.keys.first.should be(ports[1])
            both.size.should eq(2)
            first_writer.close
            terminal = set.wait_result(1.second)
            terminal[ports[0]].hangup?.should be_true
            terminal.size.should eq(1)
          end
          ports.each(&.close)
        end
      end
    end

    it "rejects invalid and stale registrations instead of reporting readiness" do
      IO.pipe do |_, writer|
        port = PipeEventPort.new(writer.fd).tap(&.open(:write))
        invalid = PipeEventPort.new(Int32::MAX).tap(&.open(:read))
        SerialPort::EventSet.open do |set|
          expect_raises(ArgumentError) { set.wait_result(1.second) }
          set.add(port, :tx_ready).add(invalid, :rx_ready)
          expect_raises(ArgumentError) { set.wait_result(Time::Span::ZERO) }
          error = expect_raises(SerialPort::OSError) { set.wait_result(1.second) }
          error.os_error_code.should eq(Errno::EBADF.value)
          invalid.close
          invalid.open(:read)
          expect_raises(SerialPort::ClosedError) { set.wait_result(1.second) }
          set.closed?.should be_true
        end
        port.close
        invalid.close
      end
    end

    it "discards descriptor and registration arrays when closing" do
      IO.pipe do |reader, _|
        port = PipeEventPort.new(reader.fd).tap(&.open(:read))
        set = StorageEventSet.new.add(port, :rx_ready)
        descriptors = set.descriptor_storage
        registrations = set.registration_storage
        set.close
        set.descriptor_storage.same?(descriptors).should be_false
        set.registration_storage.same?(registrations).should be_false
        set.empty?.should be_true
        port.close
      end
    end

    it "reports invalid registrations even when another descriptor is ready" do
      IO.pipe do |_, writer|
        port = PipeEventPort.new(writer.fd).tap(&.open(:write))
        invalid = PipeEventPort.new(Int32::MAX).tap(&.open(:read))
        SerialPort::EventSet.open do |set|
          set.add(port, :tx_ready).add(invalid, :rx_ready)
          error = expect_raises(SerialPort::OSError) { set.wait(1.second) }
          error.os_error_code.should eq(Errno::EBADF.value)
        end
        port.close
        invalid.close
      end
    end

    it "wakes for a writable descriptor before the timeout" do
      IO.pipe do |_, writer|
        port = PipeEventPort.new(writer.fd)
        port.open(:write)
        set = SerialPort::EventSet.new
        begin
          set.add(port, :tx_ready)
          before = SerialPort::Timeout.conversions
          Time.measure { set.wait(2.seconds) }.should be < 1.second
          SerialPort::Timeout.conversions.should eq(before + 1)
        ensure
          set.close
          port.close
        end
      end
    end

    it "includes a port added after earlier waits on the same set" do
      IO.pipe do |first, first_writer|
        IO.pipe do |second, _|
          IO.pipe do |third, third_writer|
            ports = [first, second, third].map { |io| PipeEventPort.new(io.fd).tap(&.open(:read)) }
            set = SerialPort::EventSet.new
            begin
              set.add(ports[0], :rx_ready).add(ports[1], :rx_ready)
              first_writer.write_byte(1_u8)
              first_writer.flush
              set.wait
              set.wait(1.second)
              first.read_byte.should eq(1_u8)

              set.add(ports[2], :rx_ready)
              third_writer.write_byte(2_u8)
              third_writer.flush
              Time.measure { set.wait(2.seconds) }.should be < 1.second
              third.read_byte.should eq(2_u8)
              ports.map(&.handle_queries).should eq([1, 1, 1])
            ensure
              set.close
              ports.each(&.close)
            end
          end
        end
      end
    end

    it "wakes for either of two registered input descriptors" do
      IO.pipe do |first, first_writer|
        IO.pipe do |second, second_writer|
          ports = [first, second].map { |io| PipeEventPort.new(io.fd).tap(&.open(:read)) }
          set = SerialPort::EventSet.new
          begin
            ports.each { |port| set.add(port, :rx_ready) }
            [{second, second_writer}, {first, first_writer}].each do |reader, writer|
              writer.write_byte(42_u8)
              writer.flush
              before = SerialPort::Timeout.conversions
              Time.measure { set.wait }.should be < 1.second
              SerialPort::Timeout.conversions.should eq(before)
              Time.measure { set.wait(2.seconds) }.should be < 1.second
              reader.read_byte.should eq(42_u8)
            end
            Time.measure { set.wait(20.milliseconds) }.should be >= 15.milliseconds
            ports.map(&.handle_queries).should eq([1, 1])
          ensure
            set.close
            ports.each(&.close)
          end
        end
      end
    end

    it "waits for timeout and readiness and rejects a reopened port" do
      IO.pipe do |reader, writer|
        port = PipeEventPort.new(reader.fd)
        port.open(:read_write)
        set = SerialPort::EventSet.new
        begin
          set.add(port, :rx_ready)
          expect_raises(ArgumentError) { set.add(port, :tx_ready) }
          expect_raises(ArgumentError) { set.wait(Time::Span::ZERO) }
          Time.measure { set.wait(20.milliseconds) }.should be >= 15.milliseconds
          writer.write_byte(1_u8)
          writer.flush
          Time.measure { set.wait(2.seconds) }.should be < 1.second
          reader.read_byte.should eq(1_u8)
          port.close
          port.open(:read_write)
          expect_raises(SerialPort::ClosedError) { set.wait(1.millisecond) }
          set.closed?.should be_true
        ensure
          set.close
          port.close
        end
      end
    end
  end
{% end %}

{% unless flag?(:unix) %}
  describe SerialPort::EventSet, "#wait_result" do
    it "reports unsupported readiness inspection without performing a wait" do
      port = TestPort.new.tap(&.open(:read))
      RegistrationSet.open do |set|
        set.add(port, :rx_ready)
        expect_raises(SerialPort::UnsupportedOperationError) { set.wait_result(1.second) }
        results = Hash(SerialPort::Port, SerialPort::WaitStatus).new.compare_by_identity
        expect_raises(SerialPort::UnsupportedOperationError) { set.wait_result_into(results, 1.second) }
        set.closed?.should be_false
      end
      port.close
    end
  end
{% end %}
