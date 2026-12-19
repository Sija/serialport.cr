require "./spec_helper"

private class EventPort < SerialPort::Port
  def initialize
    @ptr = Pointer(LibSerialPort::Port).null
  end

  private def native_open(mode)
    LibSerialPort::Return::OK
  end

  private def native_close
    LibSerialPort::Return::OK
  end
end

private class RegistrationSet < SerialPort::EventSet
  private def native_add(port, events)
    LibSerialPort::Return::OK
  end
end

describe SerialPort::EventSet do
  it "invalidates the entire set when any registered port closes" do
    first, second = EventPort.new, EventPort.new
    first.open(:read_write)
    second.open(:read_write)
    RegistrationSet.open do |set|
      set.add(first, :rxready)
      set.add(second, :txready)
      second.close
      expect_raises(SerialPort::ClosedError) { set.wait(1.millisecond) }
      set.closed?.should be_true
    end
    first.close
  end

  it "rejects empty waits, closed ports, invalid masks and double ownership" do
    port = EventPort.new
    set = SerialPort::EventSet.new
    begin
      expect_raises(ArgumentError) { set.wait(1.millisecond) }
      expect_raises(ArgumentError) { set.add(port, :none) }
      expect_raises(SerialPort::ArgumentError) { set.add(port, :rxready) }
      expect_raises(SerialPort::Error) { set.dup }
    ensure
      set.close
    end
    set.close
    expect_raises(SerialPort::ClosedError) { set.wait(1.millisecond) }
    expect_raises(SerialPort::ClosedError) { set.add(port, :rxready) }
  end

  it "closes a scoped set when its block raises" do
    opened = nil
    expect_raises(Exception, "cancel") do
      SerialPort::EventSet.open do |set|
        opened = set
        raise "cancel"
      end
    end
    opened.not_nil!.closed?.should be_true
  end

  it "releases the native set on registration failure" do
    port = EventPort.new
    port.open(:read_write)
    set = SerialPort::EventSet.new
    # The native library rejects a null port even though the test double is open.
    expect_raises(SerialPort::ArgumentError) { set.add(port, :rxready) }
    set.closed?.should be_true
    set.close
  end
end

{% if flag?(:unix) %}
  # Supply pipe descriptors through libserialport's public event-set layout.
  # Native wait and teardown run unchanged, without requiring modem control.
  private class PipeEventSet < SerialPort::EventSet
    def initialize(@fd : Int32)
      super()
    end

    private def native_add(port, events)
      handles = LibC.malloc(sizeof(Int32)).as(Int32*)
      masks = LibC.malloc(sizeof(LibSerialPort::Event)).as(LibSerialPort::Event*)
      handles.value = @fd
      masks.value = events
      @ptr.value.handles = handles.as(Void*)
      @ptr.value.masks = masks
      @ptr.value.count = 1_u32
      LibSerialPort::Return::OK
    end
  end

  describe SerialPort::EventSet do
    it "waits for timeout and readiness and rejects a reopened port" do
      IO.pipe do |reader, writer|
        port = EventPort.new
        port.open(:read_write)
        set = PipeEventSet.new(reader.fd)
        begin
          set.add(port, :rxready)
          expect_raises(ArgumentError) { set.add(port, :txready) }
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
