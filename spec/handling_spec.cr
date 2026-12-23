require "./spec_helper"

private class NamedTestPort < TestPort
  getter name : String

  def initialize(@name : String)
    super()
  end
end

private class LookupPort < SerialPort::Port
  class_getter lookups = 0
  getter requested_name : String?

  private def native_lookup_port(name : String) : LibSerialPort::Port*
    @@lookups += 1
    @requested_name = name
    Pointer(LibSerialPort::Port).null
  end
end

# Closes itself while an access check reads its mode, as a close from
# another thread can between the state and mode checks.
private class ClosingOnModePort < TestPort
  property? close_on_mode = false

  def mode : SerialPort::Mode?
    if close_on_mode?
      self.close_on_mode = false
      close
    end
    super
  end
end

private class FailedOpenPort < TestPort
  private def native_open(mode)
    SerialPort::ReturnCode::ErrArg
  end
end

private class EnumerationPort < TestPort
  class_getter releases = 0
  class_getter copies = 0
  class_getter name_reads = 0
  getter name : String

  def self.copy_from(port : LibSerialPort::Port*) : SerialPort::Port
    new(port)
  end

  def initialize(port : LibSerialPort::Port*)
    super()
    @name = String.new(port.as(UInt8*))
    @@copies += 1
  end

  private def self.native_list_ports : LibSerialPort::Port**
    make_port_list(["port-1", "port-2"])
  end

  private def self.make_port_list(names : Array(String)) : LibSerialPort::Port**
    # Fake handles are opaque and are never passed to native functions.
    list = Pointer(LibSerialPort::Port*).malloc(names.size + 1)
    names.each_with_index do |name, index|
      bytes = Bytes.new(name.bytesize + 1)
      bytes.copy_from(name.to_slice)
      list[index] = bytes.to_unsafe.as(LibSerialPort::Port*)
    end
    list[names.size] = Pointer(LibSerialPort::Port).null
    list
  end

  private def self.native_free_port_list(list : LibSerialPort::Port**) : Nil
    # Invalidate borrowed names when their list is released.
    i = 0
    while port = list[i]
      port.as(UInt8*).value = 0_u8
      i += 1
    end
    @@releases += 1
  end

  private def self.native_port_name(port : LibSerialPort::Port*) : UInt8*
    @@name_reads += 1
    port.as(UInt8*)
  end
end

private class EmptyEnumerationPort < EnumerationPort
  private def self.native_list_ports : LibSerialPort::Port**
    Pointer(LibSerialPort::Port*).malloc(1, Pointer(LibSerialPort::Port).null)
  end
end

private class SingleEnumerationPort < EnumerationPort
  private def self.native_list_ports : LibSerialPort::Port**
    make_port_list(["port-1"])
  end
end

private def first_enumerated_port : SerialPort::Port
  EnumerationPort.each { |port| return port }
  raise "Expected a port"
end

private def first_enumerated_name : String
  EnumerationPort.each_name { |name| return name }
  raise "Expected a name"
end

describe SerialPort::Port do
  it "does not require a pointer constructor on subclasses for discovery or copying" do
    classes = [EmptyEnumerationPort] of SerialPort::Port.class
    classes.first.to_a.should be_empty
    expect_raises(ArgumentError, "Null port descriptor") do
      NamedTestPort.copy_from(Pointer(LibSerialPort::Port).null)
    end
  end

  it "rejects invalid opening modes before looking up the device" do
    before = LookupPort.lookups
    {SerialPort::Mode::None, SerialPort::Mode.new(8)}.each do |mode|
      expect_raises(ArgumentError, "Invalid port mode") { LookupPort.open("device", mode) }
      expect_raises(ArgumentError, "Invalid port mode") { LookupPort.open(Path["device"], mode) { fail "yielded" } }
    end
    LookupPort.lookups.should eq(before)
  end

  it "reports access permissions only while the connection is open" do
    port = TestPort.new
    port.readable?.should be_false
    port.writable?.should be_false
    port.open(:read) do
      port.readable?.should be_true
      port.writable?.should be_false
    end
    port.open(:write) do
      port.readable?.should be_false
      port.writable?.should be_true
    end
    port.open
    port.readable?.should be_true
    port.writable?.should be_true
    port.close
    port.readable?.should be_false
    port.writable?.should be_false
    port.open
    port.finalize
    port.readable?.should be_false
    port.writable?.should be_false
  end

  it "inspects the port state without consulting a native descriptor" do
    port = TestPort.new
    port.inspect.should eq("#<TestPort state=Closed>")
    port.open
    port.inspect.should eq("#<TestPort state=Open mode=ReadWrite>")
    port.finalize
    port.inspect.should eq("#<TestPort state=Finalized>")
  end

  it "opens with or without a block and defaults to read/write mode" do
    port = NamedTestPort.open("test")
    port.open?.should be_true
    port.mode.should eq(SerialPort::Mode::ReadWrite)
    port.close.should be_true
    port.mode.should be_nil
    port.open.should be_true
    port.close

    result = NamedTestPort.open("test", :read) do |opened|
      opened.mode.should eq(SerialPort::Mode::Read)
      opened
    end
    result.closed?.should be_true
    result.mode.should be_nil
  end

  it "looks up a path without normalizing its device name or opening it" do
    path = Path.new("devices//../test")
    port = LookupPort.new(path)
    port.requested_name.should eq("devices//../test")
    port.closed?.should be_true
    port.mode.should be_nil
  end

  it "opens ports by path through the receiving class's string constructor" do
    path = Path.new("devices//../test")
    port = NamedTestPort.open(path, :write)
    port.name.should eq(path.to_s)
    port.open?.should be_true
    port.mode.should eq(SerialPort::Mode::Write)
    port.close.should be_true

    opened = NamedTestPort.open(path, :read) do |connection|
      connection.name.should eq(path.to_s)
      connection.mode.should eq(SerialPort::Mode::Read)
      connection
    end
    opened.closed?.should be_true
    opened.mode.should be_nil
  end

  it "closes path-opened ports even when the block raises" do
    opened = nil
    original = Exception.new("read failed")
    failure = expect_raises(Exception) do
      NamedTestPort.open(Path.new("test")) do |port|
        opened = port
        raise original
      end
    end
    failure.should be(original)
    opened.should_not(be_nil).closed?.should be_true
  end

  it "rejects empty and NUL-containing device paths" do
    empty = Path.new("")
    expect_raises(ArgumentError, "Empty port name") { SerialPort::Port.new(empty) }
    expect_raises(ArgumentError, "Empty port name") { SerialPort::Port.open(empty) }
    expect_raises(ArgumentError, "Empty port name") { SerialPort::Port.open(empty) { fail "yielded" } }
    # Path itself rejects NUL bytes before lookup.
    expect_raises(ArgumentError) { SerialPort::Port.new(Path.new("test\0ignored")) }
    expect_raises(ArgumentError, "NUL") { SerialPort::Port.open("test\0ignored") }
  end

  it "is reopenable only while closed and not retired" do
    port = TestPort.new
    port.reopenable?.should be_true
    port.open
    port.reopenable?.should be_false
    port.close
    port.reopenable?.should be_true
    port.finalize
    port.reopenable?.should be_false

    disconnected = DisconnectedPort.new("test")
    disconnected.open
    expect_raises(SerialPort::OSError) { disconnected.close }
    disconnected.reopenable?.should be_false
  end

  it "tracks only the mode of the current open connection" do
    port = TestPort.new
    port.mode.should be_nil
    port.open(:read).should be_true
    port.mode.should eq(SerialPort::Mode::Read)
    port.open(:write).should be_false
    port.mode.should eq(SerialPort::Mode::Read)
    port.close
    port.mode.should be_nil
    port.open(:write).should be_true
    port.mode.should eq(SerialPort::Mode::Write)
    port.finalize
    port.mode.should be_nil
  end

  it "reports a port closed during an access check as closed" do
    port = ClosingOnModePort.new
    port.open(:read)
    # Another thread closes the port after the state check passed.
    port.close_on_mode = true
    expect_raises(SerialPort::ClosedError) { port.read_some(4, 10.milliseconds) }

    port.open(:read)
    expect_raises(SerialPort::InvalidStateError, "not writable") { port.write_up_to(Bytes.new(1), 10.milliseconds) }
    port.close
  end

  it "does not report a mode when opening fails" do
    port = FailedOpenPort.new
    expect_raises(SerialPort::InvalidArgumentError) { port.open(:read_write) }
    port.mode.should be_nil
    port.closed?.should be_true
    port.readable?.should be_false
    port.writable?.should be_false
  end

  it "allows a copied port to escape early enumeration" do
    releases = EnumerationPort.releases
    copies = EnumerationPort.copies
    first = EnumerationPort.each { |port| break port }
    EnumerationPort.releases.should eq(releases + 1)
    EnumerationPort.copies.should eq(copies + 1)
    first.should_not(be_nil).name.should eq("port-1")
  end

  it "releases the native list on nonlocal return from enumeration" do
    releases = EnumerationPort.releases
    copies = EnumerationPort.copies
    first_enumerated_port.name.should eq("port-1")
    EnumerationPort.releases.should eq(releases + 1)
    EnumerationPort.copies.should eq(copies + 1)
  end

  it "releases the native list even when the enumeration block raises" do
    releases = EnumerationPort.releases
    copies = EnumerationPort.copies
    original = Exception.new("stop enumeration")
    failure = expect_raises(Exception) do
      EnumerationPort.each { raise original }
    end
    failure.should be(original)
    EnumerationPort.releases.should eq(releases + 1)
    EnumerationPort.copies.should eq(copies + 1)
  end

  it "stops copying descriptors as soon as find succeeds" do
    releases = EnumerationPort.releases
    copies = EnumerationPort.copies
    match = EnumerationPort.find { |port| port.name == "port-1" }
    match.should_not(be_nil).closed?.should be_true
    EnumerationPort.copies.should eq(copies + 1)
    EnumerationPort.releases.should eq(releases + 1)
    EnumerationPort.map(&.name).should eq(["port-1", "port-2"])
  end

  it "counts enumerated ports without copying descriptors" do
    releases = EnumerationPort.releases
    copies = EnumerationPort.copies
    EnumerationPort.size.should eq(2)
    EnumerationPort.empty?.should be_false
    EnumerationPort.releases.should eq(releases + 2)
    EnumerationPort.copies.should eq(copies)
  end

  it "counts an empty list without copying descriptors" do
    releases = EmptyEnumerationPort.releases
    copies = EmptyEnumerationPort.copies
    EmptyEnumerationPort.size.should eq(0)
    EmptyEnumerationPort.empty?.should be_true
    EmptyEnumerationPort.releases.should eq(releases + 2)
    EmptyEnumerationPort.copies.should eq(copies)
  end

  {% for port_type, count in [EmptyEnumerationPort, SingleEnumerationPort, EnumerationPort] %}
    it "checks {{ count }} available ports without copying descriptors" do
      releases = {{ port_type }}.releases
      copies = {{ port_type }}.copies
      {{ port_type }}.any?.should eq({{ count }} > 0)
      {{ port_type }}.none?.should eq({{ count }} == 0)
      {{ port_type }}.one?.should eq({{ count }} == 1)
      {{ port_type }}.releases.should eq(releases + 3)
      {{ port_type }}.copies.should eq(copies)
    end
  {% end %}

  it "preserves block-based enumeration predicates" do
    EnumerationPort.any? { |port| port.name == "missing" }.should be_false
    EnumerationPort.none? { |port| port.name == "missing" }.should be_true
    EnumerationPort.one? { |port| port.name == "port-2" }.should be_true
  end

  it "preserves pattern-based enumeration predicates" do
    EnumerationPort.any?(SerialPort::Port).should be_true
    EnumerationPort.none?(SerialPort::Port).should be_false
    EnumerationPort.one?(SerialPort::Port).should be_false

    SingleEnumerationPort.any?(String).should be_false
    SingleEnumerationPort.none?(String).should be_true
    SingleEnumerationPort.one?(String).should be_false
    SingleEnumerationPort.one?(SerialPort::Port).should be_true
  end

  it "copies names in native list order without copying descriptors" do
    releases = EnumerationPort.releases
    copies = EnumerationPort.copies
    names = EnumerationPort.names
    EnumerationPort.releases.should eq(releases + 1)
    EnumerationPort.copies.should eq(copies)
    names.should eq(["port-1", "port-2"])
  end

  it "yields owned names without copying port descriptors" do
    releases = EnumerationPort.releases
    copies = EnumerationPort.copies
    names = [] of String
    EnumerationPort.each_name do |name|
      EnumerationPort.releases.should eq(releases)
      names << name
    end
    EnumerationPort.releases.should eq(releases + 1)
    EnumerationPort.copies.should eq(copies)
    names.should eq(["port-1", "port-2"])
  end

  it "stops reading names and releases the list on an early break" do
    releases = EnumerationPort.releases
    copies = EnumerationPort.copies
    reads = EnumerationPort.name_reads
    name = EnumerationPort.each_name { |value| break value }
    EnumerationPort.releases.should eq(releases + 1)
    EnumerationPort.copies.should eq(copies)
    EnumerationPort.name_reads.should eq(reads + 1)
    name.should eq("port-1")
  end

  it "releases the native list on nonlocal return from name enumeration" do
    releases = EnumerationPort.releases
    copies = EnumerationPort.copies
    reads = EnumerationPort.name_reads
    first_enumerated_name.should eq("port-1")
    EnumerationPort.releases.should eq(releases + 1)
    EnumerationPort.copies.should eq(copies)
    EnumerationPort.name_reads.should eq(reads + 1)
  end

  it "releases the native list when the name enumeration block raises" do
    releases = EnumerationPort.releases
    copies = EnumerationPort.copies
    original = Exception.new("stop enumeration")
    failure = expect_raises(Exception) do
      EnumerationPort.each_name { raise original }
    end
    failure.should be(original)
    EnumerationPort.releases.should eq(releases + 1)
    EnumerationPort.copies.should eq(copies)
  end

  it "yields no names for an empty list" do
    releases = EmptyEnumerationPort.releases
    EmptyEnumerationPort.each_name { fail "Unexpected yield" }
    EmptyEnumerationPort.releases.should eq(releases + 1)
  end

  it "returns no names for an empty list" do
    releases = EmptyEnumerationPort.releases
    copies = EmptyEnumerationPort.copies
    EmptyEnumerationPort.names.should be_empty
    EmptyEnumerationPort.releases.should eq(releases + 1)
    EmptyEnumerationPort.copies.should eq(copies)
  end

  it "collects independent ports in native list order" do
    releases = EnumerationPort.releases
    copies = EnumerationPort.copies
    ports = EnumerationPort.to_a
    EnumerationPort.releases.should eq(releases + 1)
    EnumerationPort.copies.should eq(copies + 2)
    ports.map(&.name).should eq(["port-1", "port-2"])
    ports.all?(&.closed?).should be_true
  end

  it "retires a failed handle without retrying close or permitting stale I/O" do
    port = DisconnectedPort.new("test")
    port.open(:read_write)
    expect_raises(SerialPort::OSError) { port.close }
    port.open?.should be_false
    port.retired?.should be_true
    port.mode.should be_nil
    port.readable?.should be_false
    port.writable?.should be_false
    port.close.should be_false
    expect_raises(SerialPort::ClosedError) { port.open(:read_write) }
    expect_raises(SerialPort::ClosedError) { port.read_nonblock(1) }
    expect_raises(SerialPort::ClosedError) { port.write_up_to("hello") }
    expect_raises(SerialPort::ClosedError) { port.to_unsafe }
    expect_raises(SerialPort::ClosedError) { port.name }
    expect_raises(SerialPort::ClosedError) { port.handle }
    expect_raises(SerialPort::ClosedError) { port.wait(:rx_ready, 1.millisecond) }
    port.finalize
    port.close_attempts.should eq(1)
  end

  it "distinguishes reusable closed ports from permanently retired ones" do
    port = TestPort.new
    port.retired?.should be_false
    port.open(:read_write)
    port.close
    port.retired?.should be_false
    port.finalize
    port.retired?.should be_true
    port.closed?.should be_true
  end

  it "rejects allocating reads on closed and retired ports before allocation" do
    port = TestPort.new
    {% for method in %w[read_up_to read_some read_nonblock] %}
      expect_raises(SerialPort::ClosedError) { port.{{ method.id }}(1) }
    {% end %}
    port.finalize
    {% for method in %w[read_up_to read_some read_nonblock] %}
      expect_raises(SerialPort::ClosedError) { port.{{ method.id }}(1) }
      port.{{ method.id }}(0).should be_empty
    {% end %}
  end

  it "reports a close failure after a successful operation" do
    expect_raises(SerialPort::OSError, "Disconnected") do
      DisconnectedPort.open("test") { 42 }
    end
  end

  it "preserves the original failure when cleanup also fails" do
    original = Exception.new("Read failed")
    opened = nil
    failure = expect_raises(Exception) do
      DisconnectedPort.open("test") do |port|
        opened = port
        raise original
      end
    end
    failure.should be(original)
    opened.should_not(be_nil).close_attempts.should eq(1)
  end
end

private class BrokenBackend < Log::Backend
  def initialize
    super(:sync)
  end

  def write(entry : Log::Entry)
    raise "logging failed"
  end
end

describe SerialPort do
  it "logs the secondary close failure without replacing the original exception" do
    log = SerialPort::Log
    backend, level = log.backend, log.level
    output = IO::Memory.new
    begin
      log.backend = Log::IOBackend.new(output, dispatcher: :sync)
      log.level = :warn
      expect_raises(Exception, "read failed") do
        DisconnectedPort.open("test") { raise "read failed" }
      end
      output.to_s.should contain("Failed to close test")
      output.to_s.should contain("Disconnected")
    ensure
      log.backend = backend
      log.level = level
    end
  end

  it "keeps native outcomes and the original operation error when logging fails" do
    log = SerialPort::Log
    backend, level = log.backend, log.level
    begin
      log.backend = BrokenBackend.new
      log.level = :debug
      SerialPort.check!(SerialPort::ReturnCode::Ok)
      expect_raises(SerialPort::InvalidArgumentError) { SerialPort.check!(-1) }
      original = Exception.new("read failed")
      failure = expect_raises(Exception) do
        DisconnectedPort.open("test") { raise original }
      end
      failure.should be(original)
    ensure
      log.backend = backend
      log.level = level
    end
  end
end
