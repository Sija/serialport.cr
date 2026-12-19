require "./spec_helper"

# Simulate successful and empty reads while recording the original operation.
private class BufferedReadPort < TestPort
  getter operations = [] of {Symbol, Time::Span?}

  def initialize(@count : Int32)
    super()
    open
  end

  {% for method in [:read_up_to, :read_some, :read_nonblock] %}
    def {{ method.id }}(buffer : Bytes{% unless method == :read_nonblock %}, timeout : Time::Span? = nil{% end %}) : Int32
      operations << { {{ method }}, {% if method == :read_nonblock %} nil {% else %} timeout {% end %} }
      buffer.copy_from(Bytes[0x01, 0x02][0, @count])
      @count
    end
  {% end %}
end

describe SerialPort::Port, "block reads" do
  {% for method in [:read_up_to, :read_some, :read_nonblock] %}
    it "yields the received prefix of the caller's buffer and returns its count from {{ method.id }}" do
      port = BufferedReadPort.new(2)
      buffer = Bytes.new(4, 0xff_u8)
      yielded = 0
      count = port.{{ method.id }}(buffer{% unless method == :read_nonblock %}, timeout: 1.second{% end %}) do |bytes|
        yielded += 1
        bytes.should eq(Bytes[1, 2])
        bytes.to_unsafe.should eq(buffer.to_unsafe)
        bytes[1] = 3
        :ignored_block_result
      end
      count.should eq(2)
      buffer.should eq(Bytes[1, 3, 255, 255])
      yielded.should eq(1)
      port.operations.should eq([{ {{ method }}, {% if method == :read_nonblock %} nil {% else %} 1.second {% end %} }])
    end

    it "does not yield on an empty result from {{ method.id }}" do
      port = BufferedReadPort.new(0)
      port.{{ method.id }}(Bytes.new(4)) { fail "Unexpected yield" }.should eq(0)
      port.operations.should eq([{ {{ method }}, nil}])
    end

    it "preserves input validation and empty buffer behavior of {{ method.id }}" do
      port = TestPort.new
      port.{{ method.id }}(Bytes.empty) { fail "Unexpected yield" }.should eq(0)
      expect_raises(ArgumentError, "Read-only buffer") do
        port.{{ method.id }}("abc".to_slice) { fail "Unexpected yield" }
      end
      expect_raises(SerialPort::ClosedError) do
        port.{{ method.id }}(Bytes.new(4)) { fail "Unexpected yield" }
      end
      {% unless method == :read_nonblock %}
        expect_raises(ArgumentError, "Zero timeout") do
          port.{{ method.id }}(Bytes.empty, Time::Span::ZERO) { fail "Unexpected yield" }
        end
      {% end %}
    end

    it "propagates callback errors without repeating {{ method.id }}" do
      port = BufferedReadPort.new(1)
      expect_raises(Exception, "Callback failed") do
        port.{{ method.id }}(Bytes.new(4)) { raise "Callback failed" }
      end
      port.operations.should eq([{ {{ method }}, nil}])
    end
  {% end %}
end
