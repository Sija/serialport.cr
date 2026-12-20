require "./support/config_trace"

private alias ResolverInput = Int32 | SerialPort::Parity | SerialPort::RTS | SerialPort::CTS | SerialPort::DTR | SerialPort::DSR | SerialPort::XonXoff

private def exit_during_merge(settings : SerialPort::Port::Config)
  settings.merge!(baud_rate: 4800, parity: :even) do |field, _, incoming|
    return :cancelled if field == :parity
    incoming
  end
  :completed
end

VERSION_PATTERN = /^\d+(\.\d+){2,3}(-\w+)?$/

describe SerialPort do
  describe "VERSION" do
    it "should have proper format" do
      SerialPort::VERSION.should match VERSION_PATTERN
    end
  end

  describe ".lib_version" do
    it "should have proper format" do
      SerialPort.lib_version.should match VERSION_PATTERN
    end
  end

  it "groups port state and native errors under one base type" do
    SerialPort::ClosedError.new.should be_a(SerialPort::Error)
    SerialPort::ConfigurationConflictError.new.should be_a(SerialPort::Error)
    SerialPort::InvalidArgumentError.new.should be_a(SerialPort::Error)
  end

  it "accepts success and preserves native error codes" do
    SerialPort.check!(SerialPort::ReturnCode::Ok)
    rc = SerialPort::ReturnCode::ErrArg
    error = expect_raises(SerialPort::InvalidArgumentError) { SerialPort.check!(rc) }
    error.return_code.should eq(rc)
  end

  it "provides exception messages alongside structured error codes" do
    error = SerialPort::OSError.new("Device disconnected", 5)
    error.message.should eq("Device disconnected (5)")
    error.os_error_code.should eq(5)
    error.return_code.should eq(SerialPort::ReturnCode::ErrFail)
    [-1, -3, -4, -99].each do |code|
      failure = expect_raises(SerialPort::NativeError) { SerialPort.check!(code) }
      failure.message.should eq(failure.to_s)
      failure.message.should_not be_nil
    end
  end

  it "distinguishes counts from error codes" do
    SerialPort.check!(123).should eq(123)
    expect_raises(SerialPort::MemoryAllocationError) { SerialPort.check!(-3) }
    expect_raises(SerialPort::NotSupportedError) { SerialPort.check!(-4) }
    error = expect_raises(SerialPort::NativeError) { SerialPort.check!(-99) }
    error.return_code.value.should eq(-99)
  end
end

describe SerialPort::Port::Config do
  it "is empty only when every setting is unspecified" do
    config = SerialPort::Port::Config.new
    config.empty?.should be_true
    config.baud_rate = 0
    config.empty?.should be_false
    config.baud_rate = nil
    config.xon_xoff = :disabled
    config.empty?.should be_false
    config.xon_xoff = nil
    config.empty?.should be_true
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.empty? }
  end

  it "copies omitted settings, clears explicit nils and auto-casts overrides" do
    original = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd, data_bits: 8)
    copy = original.with(baud_rate: 115200, parity: nil, xon_xoff: :disabled)
    copy.baud_rate.should eq(115200)
    copy.data_bits.should eq(8)
    copy.parity.should be_nil
    copy.xon_xoff.should eq(SerialPort::XonXoff::Disabled)
    copy.data_bits = 7
    original.data_bits.should eq(8)
    original.parity.should eq(SerialPort::Parity::Odd)
    original.with.to_named_tuple.should eq(original.to_named_tuple)
    expect_raises(ArgumentError) { original.with(parity: :invalid) }
    original.finalize
    expect_raises(SerialPort::ClosedError) { original.with(**copy.to_named_tuple) }
  end

  it "applies keyword overrides before yielding and returns that same copy" do
    original = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd, data_bits: 8)
    reads = [] of Symbol
    original.read_trace = reads
    edited = nil
    before = SerialPort::Port::Config.allocations
    variant = original.with(baud_rate: 115200, parity: nil, rts: :off) do |copy|
      edited = copy
      copy.matches?(baud_rate: 115200, data_bits: 8, rts: :off).should be_true
      copy.parity.should be_nil
      copy.baud_rate = 4800
    end
    reads.should eq([:data_bits, :stop_bits, :cts, :dtr, :dsr, :xon_xoff])
    SerialPort::Port::Config.allocations.should eq(before + 1)
    variant.should be(edited)
    variant.to_unsafe.should_not eq(original.to_unsafe)
    variant.baud_rate.should eq(4800)
    original.matches?(baud_rate: 9600, parity: :odd).should be_true
    original.rts.should be_nil
  end

  it "rejects invalid overrides or a finalized source before yielding a copy" do
    original = SerialPort::Port::Config.new
    expect_raises(ArgumentError) { original.with(parity: :invalid) { fail "yielded" } }
    values = original.to_named_tuple
    original.finalize
    expect_raises(SerialPort::ClosedError) { original.with(**values) { fail "yielded" } }
  end

  it "edits an independent copy in assignment order and returns it" do
    original = SerialPort::Port::Config.new(baud_rate: 9600)
    original.flow_control = :rts_cts
    before = original.to_named_tuple
    variant = original.with do |settings|
      settings.flow_control = :none
      settings.rts = :on
      :ignored
    end
    variant.matches?(baud_rate: 9600, rts: :on, cts: :ignore).should be_true
    original.to_named_tuple.should eq(before)
  end

  it "leaves the original unchanged if editing the copy raises" do
    original = SerialPort::Port::Config.new(baud_rate: 9600)
    error = Exception.new("edit failed")
    expect_raises(Exception) do
      original.with do |settings|
        settings.baud_rate = nil
        raise error
      end
    end.should be(error)
    original.baud_rate.should eq(9600)
    original.finalize
    expect_raises(SerialPort::ClosedError) { original.with { fail "yielded" } }
  end

  it "compares every setting symmetrically, including unspecified values" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :none)
    copy = config.dup
    config.same_settings?(copy).should be_true
    copy.xon_xoff = :disabled
    copy.matches?(config).should be_true
    copy.same_settings?(config).should be_false
    config.same_settings?(copy).should be_false
    copy.xon_xoff = nil
    copy.baud_rate = 0
    config.same_settings?(copy).should be_false
    copy.finalize
    expect_raises(SerialPort::ClosedError) { config.same_settings?(copy) }
    expect_raises(SerialPort::ClosedError) { copy.same_settings?(config) }
  end

  it "recognizes itself without reading settings but rejects finalized comparisons" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :none)
    reads = [] of Symbol
    config.read_trace = reads
    config.same_settings?(config).should be_true
    config.matches?(config).should be_true
    reads.should be_empty
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.same_settings?(config) }
    expect_raises(SerialPort::ClosedError) { config.matches?(config) }
  end

  it "stops reading both configs at the first mismatch and skips unspecified expectations" do
    actual = SerialPort::Port::Config.new(baud_rate: 9600, parity: :none, xon_xoff: :disabled)
    expected = actual.with(baud_rate: 4800, parity: :odd)
    actual_reads = [] of Symbol
    expected_reads = [] of Symbol
    actual.read_trace = actual_reads
    expected.read_trace = expected_reads
    actual.same_settings?(expected).should be_false
    actual_reads.should eq([:baud_rate])
    expected_reads.should eq([:baud_rate])

    actual_reads.clear
    expected_reads.clear
    expected.baud_rate = nil
    actual.matches?(expected).should be_false
    actual_reads.should eq([:parity])
    expected_reads.should eq([:baud_rate, :data_bits, :parity])
  end

  it "matches partial configs and their keyword equivalents identically" do
    actual = SerialPort::Port::Config.new(baud_rate: 9600, parity: :none)
    [actual, actual.with(baud_rate: nil), actual.with(parity: :even), actual.with(data_bits: 8)].each do |expected|
      actual.matches?(expected).should eq(actual.matches?(**expected.to_named_tuple))
    end
  end

  it "matches typed keywords without requiring a second configuration" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :none, xon_xoff: :disabled)
    config.matches?(parity: :none, baud_rate: 9600, data_bits: nil).should be_true
    config.matches?(**config.to_named_tuple).should be_true
    config.matches?(parity: :even).should be_false
    config.matches?(stop_bits: 1).should be_false
    config.matches?(baud_rate: nil).should be_true
    config.matches?.should be_true
    expect_raises(ArgumentError) { config.matches?(baud_rate: -1) }
    expect_raises(ArgumentError) { config.matches?(baud_rate: 115200, parity: :invalid) }
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.matches?(parity: nil) }
  end

  it "validates all expectations before reading and stops at the first mismatch" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :none, xon_xoff: :disabled)
    reads = [] of Symbol
    config.read_trace = reads
    config.matches?(baud_rate: 115200, parity: :none, xon_xoff: :disabled).should be_false
    reads.should eq([:baud_rate])

    reads.clear
    expect_raises(ArgumentError, "parity") { config.matches?(baud_rate: 115200, parity: :invalid, xon_xoff: :disabled) }
    reads.should be_empty

    reads.clear
    config.matches?(baud_rate: 9600, parity: :even, xon_xoff: :disabled).should be_false
    reads.should eq([:baud_rate, :parity])

    reads.clear
    config.matches?(baud_rate: 9600, parity: :none, xon_xoff: :disabled).should be_true
    reads.should eq([:baud_rate, :parity, :xon_xoff])
  end

  it "matches only settings specified by the expected configuration" do
    actual = SerialPort::Port::Config.new(baud_rate: 9600, parity: :none, xon_xoff: :disabled)
    expected = SerialPort::Port::Config.new(parity: :none)
    actual.matches?(expected).should be_true
    expected.matches?(actual).should be_false
    actual.matches?(expected.with(parity: :odd)).should be_false
    actual.matches?(expected.with(xon_xoff: :in_out)).should be_false
    actual.matches?(actual).should be_true
    actual.matches?(SerialPort::Port::Config.new).should be_true
  end

  it "rejects finalized configurations on either side of a match" do
    empty = SerialPort::Port::Config.new
    retired = empty.dup
    retired.finalize
    expect_raises(SerialPort::ClosedError) { retired.matches?(empty) }
    expect_raises(SerialPort::ClosedError) { empty.matches?(retired) }
  end

  it "merges non-nil keywords into one copy without reading overridden fields" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd, data_bits: 8)
    reads = [] of Symbol
    config.read_trace = reads
    before = SerialPort::Port::Config.allocations
    merged = config.merge(baud_rate: 0, parity: :none, data_bits: nil)
    SerialPort::Port::Config.allocations.should eq(before + 1)
    reads.should eq([:data_bits, :stop_bits, :rts, :cts, :dtr, :dsr, :xon_xoff])
    merged.matches?(baud_rate: 0, parity: :none, data_bits: 8).should be_true
    config.matches?(baud_rate: 9600, parity: :odd).should be_true
    config.merge(parity: nil).same_settings?(config).should be_true
    config.merge.to_unsafe.should_not eq(config.to_unsafe)
  end

  it "merges keywords in place without allocating or writing unspecified fields" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
    writes = [] of Symbol
    config.write_trace = writes
    before = SerialPort::Port::Config.allocations
    config.merge!(baud_rate: 0, parity: nil, xon_xoff: :disabled).should be(config)
    config.merge!(parity: nil).merge!.should be(config)
    SerialPort::Port::Config.allocations.should eq(before)
    writes.should eq([:baud_rate, :xon_xoff])
    config.matches?(baud_rate: 0, parity: :odd, xon_xoff: :disabled).should be_true
  end

  it "checks keyword merge inputs before touching settings, even for empty merges" do
    config = SerialPort::Port::Config.new(baud_rate: 9600)
    writes = [] of Symbol
    config.write_trace = writes
    expect_raises(ArgumentError) { config.merge!(baud_rate: 4800, parity: :invalid) }
    expect_raises(ArgumentError) { config.merge(baud_rate: -1) }
    writes.should be_empty
    all_fields = config.to_named_tuple
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.merge(**all_fields) }
    expect_raises(SerialPort::ClosedError) { config.merge! }
  end

  it "accepts a reusable typed resolver with native and keyword overrides" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
    overrides = SerialPort::Port::Config.new(baud_rate: 4800, parity: :even)
    resolver = ->(field : Symbol, left : ResolverInput, right : ResolverInput) { field == :baud_rate ? left : right }

    copy = config.merge(overrides, &resolver)
    copy.matches?(baud_rate: 9600, parity: :even).should be_true
    config.merge!(baud_rate: 4800, parity: :even, &resolver).same_settings?(copy).should be_true
  end

  it "uses next as the result for just one conflict" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
    config.merge!(baud_rate: 4800, parity: :even) do |field, _, incoming|
      next if field == :baud_rate
      incoming
    end
    config.baud_rate.should be_nil
    config.parity.should eq(SerialPort::Parity::Even)
  end

  it "returns the break value or exits the caller without committing earlier resolutions" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
    config.write_trace = writes = [] of Symbol
    result = config.merge!(baud_rate: 4800, parity: :even) do |field, _, incoming|
      break :cancelled if field == :parity
      incoming
    end
    result.should eq(:cancelled)
    exit_during_merge(config).should eq(:cancelled)
    writes.should be_empty
  end

  it "resolves keyword conflicts from a stable snapshot into one independent copy" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd, data_bits: 8)
    before = SerialPort::Port::Config.allocations
    conflicts = [] of Symbol
    copy = config.merge(baud_rate: 4800, parity: :none, data_bits: nil, stop_bits: 2) do |field, left, right|
      conflicts << field
      config.parity = :even
      field == :parity ? left : right
    end
    SerialPort::Port::Config.allocations.should eq(before + 1)
    conflicts.should eq([:baud_rate, :parity])
    copy.matches?(baud_rate: 4800, parity: :odd, data_bits: 8, stop_bits: 2).should be_true
    config.parity.should eq(SerialPort::Parity::Even)
  end

  it "resolves only specified keywords in place and clears fields on nil results" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
    config.read_trace = reads = [] of Symbol
    config.write_trace = writes = [] of Symbol
    before = SerialPort::Port::Config.allocations
    config.merge!(baud_rate: nil) { fail "yielded" }.should be(config)
    result = config.merge!(baud_rate: nil, parity: :even, stop_bits: 2) do |field, _, _|
      field.should eq(:parity)
      nil
    end
    result.should be(config)
    SerialPort::Port::Config.allocations.should eq(before)
    reads.should eq([:parity, :stop_bits])
    writes.should eq([:parity, :stop_bits])
    config.parity.should be_nil
    config.matches?(baud_rate: 9600, stop_bits: 2).should be_true
  end

  it "checks keyword inputs before resolving and results before writing" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
    config.read_trace = reads = [] of Symbol
    config.write_trace = writes = [] of Symbol
    expect_raises(ArgumentError) { config.merge(parity: :invalid) { fail "yielded" } }
    expect_raises(ArgumentError) { config.merge!(baud_rate: -1) { fail "yielded" } }
    reads.should be_empty
    expect_raises(ArgumentError, "parity") { config.merge!(baud_rate: 0, parity: :none) { 0 } }
    writes.should be_empty
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.merge { fail "yielded" } }
    expect_raises(SerialPort::ClosedError) { config.merge! { fail "yielded" } }
  end

  it "merges specified settings without sharing or modifying either input" do
    defaults = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd, data_bits: 8)
    overrides = SerialPort::Port::Config.new(baud_rate: 115200, parity: :none, xon_xoff: :disabled)
    merged = defaults.merge(overrides)
    merged.baud_rate.should eq(115200)
    merged.parity.should eq(SerialPort::Parity::None)
    merged.data_bits.should eq(8)
    merged.xon_xoff.should eq(SerialPort::XonXoff::Disabled)
    merged.baud_rate = nil
    defaults.baud_rate.should eq(9600)
    overrides.baud_rate.should eq(115200)
    overrides.data_bits.should be_nil
  end

  it "resolves only overlapping fields, including equal and zero-valued settings" do
    defaults = SerialPort::Port::Config.new(baud_rate: 0, parity: :none, data_bits: 8, rts: :off)
    overrides = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd, stop_bits: 1, rts: :off)
    conflicts = [] of Symbol
    merged = defaults.merge(overrides) do |field, current, incoming|
      conflicts << field
      field == :baud_rate ? current : incoming
    end
    conflicts.should eq([:baud_rate, :parity, :rts])
    merged.matches?(baud_rate: 0, parity: :odd, data_bits: 8, stop_bits: 1, rts: :off).should be_true
    merged.parity = nil
    defaults.parity.should eq(SerialPort::Parity::None)
    overrides.parity.should eq(SerialPort::Parity::Odd)
  end

  it "resolves conflicts from snapshots taken before the first callback" do
    current = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
    incoming = SerialPort::Port::Config.new(baud_rate: 4800, parity: :even, stop_bits: 2)
    merged = current.merge(incoming) do |field, left, right|
      if field == :baud_rate
        current.clear
        incoming.clear
      end
      field == :parity ? left : right
    end
    merged.matches?(baud_rate: 4800, parity: :odd, stop_bits: 2).should be_true
  end

  it "accepts a computed value or nil and validates the resolved field" do
    settings = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
    merged = settings.merge(settings) { |field, _, _| field == :baud_rate ? 115200 : nil }
    merged.baud_rate.should eq(115200)
    merged.parity.should be_nil
    expect_raises(ArgumentError, "parity") { settings.merge(settings) { 9600 } }
    expect_raises(ArgumentError, "baud_rate") { settings.merge(settings) { -1 } }
    settings.matches?(baud_rate: 9600, parity: :odd).should be_true
  end

  it "identifies the expected public field type and the actual merge result" do
    config = SerialPort::Port::Config.new(parity: :odd)
    expect_raises(ArgumentError, "Invalid merge result for parity: expected SerialPort::Parity or nil, got Symbol") do
      config.merge!(config) { :none }
    end
    expect_raises(ArgumentError, "Invalid merge result for parity: expected SerialPort::Parity or nil, got SerialPort::RTS") do
      config.merge(config) { SerialPort::RTS::On }
    end
    config.parity.should eq(SerialPort::Parity::Odd)
    config.merge!(config) { SerialPort::Parity::None }
    config.parity.should eq(SerialPort::Parity::None)
    config.baud_rate = 9600
    expect_raises(ArgumentError, "Invalid merge result for baud_rate: expected Int32 or nil, got String") do
      config.merge(config) { "9600" }
    end
  end

  it "checks both inputs before resolving and propagates block failures" do
    settings = SerialPort::Port::Config.new(baud_rate: 9600)
    error = Exception.new("conflict")
    expect_raises(Exception) { settings.merge(settings) { raise error } }.should be(error)
    settings.baud_rate.should eq(9600)
    retired = settings.dup
    retired.finalize
    expect_raises(SerialPort::ClosedError) { settings.merge(retired) { fail "yielded" } }
    settings.read_trace = reads = [] of Symbol
    expect_raises(SerialPort::ClosedError) { retired.merge(settings) { fail "yielded" } }
    reads.should be_empty
  end

  it "checks both merge inputs even when every field is overridden" do
    full = SerialPort::Port::Config.new(
      baud_rate: 9600, data_bits: 8, stop_bits: 1, parity: :none,
      rts: :off, cts: :ignore, dtr: :off, dsr: :ignore, xon_xoff: :disabled,
    )
    retired = SerialPort::Port::Config.new
    retired.finalize
    expect_raises(SerialPort::ClosedError) { retired.merge(full) }
    expect_raises(SerialPort::ClosedError) { full.merge(retired) }
    full.merge(full).to_named_tuple.should eq(full.to_named_tuple)
  end

  it "skips receiver reads for empty in-place overrides but copies for merge" do
    settings = SerialPort::Port::Config.new(baud_rate: 9600)
    empty = SerialPort::Port::Config.new
    reads = [] of Symbol
    settings.read_trace = reads
    settings.merge!(empty) { fail "unexpected conflict" }.should be(settings)
    reads.should be_empty
    copy = settings.merge(empty) { fail "unexpected conflict" }
    reads.should eq(SerialPort::Port::Config::FIELDS.keys.to_a)
    copy.to_unsafe.should_not eq(settings.to_unsafe)
    copy.baud_rate.should eq(9600)

    settings.finalize
    expect_raises(SerialPort::ClosedError) { settings.merge!(empty) { fail "yielded" } }
    expect_raises(SerialPort::ClosedError) { settings.merge(empty) { fail "yielded" } }
    expect_raises(SerialPort::ClosedError) { empty.merge!(settings) { fail "yielded" } }
    expect_raises(SerialPort::ClosedError) { empty.merge(settings) { fail "yielded" } }
  end

  it "snapshots only incoming fields on the receiver before in-place resolution" do
    settings = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd, data_bits: 8)
    overrides = SerialPort::Port::Config.new(baud_rate: 4800, parity: :even)
    reads = [] of Symbol
    settings.read_trace = reads
    settings.merge!(overrides) do |field, left, right|
      reads.should eq([:baud_rate, :parity])
      if field == :baud_rate
        settings.parity = :mark
        overrides.clear
      end
      field == :parity ? left : right
    end
    reads.should eq([:baud_rate, :parity])
    settings.matches?(baud_rate: 4800, parity: :odd, data_bits: 8).should be_true
  end

  it "skips redundant self-merge access while still returning an independent copy" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :none)
    reads = [] of Symbol
    writes = [] of Symbol
    config.read_trace = reads
    config.write_trace = writes
    config.merge!(config).should be(config)
    reads.should be_empty
    writes.should be_empty
    copy = config.merge(config)
    reads.should eq(SerialPort::Port::Config::FIELDS.keys.to_a)
    writes.should be_empty
    copy.to_unsafe.should_not eq(config.to_unsafe)
    copy.matches?(baud_rate: 9600, parity: :none).should be_true
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.merge(config) }
    expect_raises(SerialPort::ClosedError) { config.merge!(config) }
  end

  it "reuses a single snapshot when resolving a self-merge" do
    settings = SerialPort::Port::Config.new(baud_rate: 9600)
    reads = [] of Symbol
    settings.read_trace = reads
    copy = settings.merge(settings) { |_, _, right| right }
    reads.should eq(SerialPort::Port::Config::FIELDS.keys.to_a)
    copy.to_unsafe.should_not eq(settings.to_unsafe)
    copy.baud_rate.should eq(9600)

    reads.clear
    settings.merge!(settings) { |_, _, right| right }
    reads.should eq(SerialPort::Port::Config::FIELDS.keys.to_a)
  end

  it "resolves conflicts in place, including explicit clears and self-merges" do
    settings = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd, data_bits: 8)
    overrides = SerialPort::Port::Config.new(baud_rate: 4800, parity: :even, stop_bits: 2)
    ptr = settings.to_unsafe
    result = settings.merge!(overrides) do |field, left, _|
      field == :parity ? nil : left
    end
    result.should be(settings)
    settings.to_unsafe.should eq(ptr)
    settings.matches?(baud_rate: 9600, data_bits: 8, stop_bits: 2).should be_true
    settings.parity.should be_nil
    overrides.parity.should eq(SerialPort::Parity::Even)
    settings.merge!(settings) { |field, _, right| field == :baud_rate ? 0 : right }
    settings.matches?(baud_rate: 0, data_bits: 8, stop_bits: 2).should be_true
  end

  it "does not commit earlier fields when a later conflict fails or exits early" do
    settings = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
    before = settings.to_named_tuple
    overrides = settings.with(baud_rate: 4800, data_bits: 7, parity: :even)
    error = Exception.new("resolver")
    expect_raises(Exception) do
      settings.merge!(overrides) do |field, _, incoming|
        raise error if field == :parity
        incoming
      end
    end.should be(error)
    settings.to_named_tuple.should eq(before)
    expect_raises(ArgumentError, "parity") do
      settings.merge!(overrides) { |field, _, incoming| field == :parity ? SerialPort::Parity::Invalid : incoming }
    end
    settings.to_named_tuple.should eq(before)
    settings.merge!(overrides) do |field, _, incoming|
      break if field == :parity
      incoming
    end
    settings.to_named_tuple.should eq(before)
  end

  it "checks both in-place merge inputs before invoking the resolver" do
    settings = SerialPort::Port::Config.new(baud_rate: 9600)
    retired = settings.dup
    retired.finalize
    expect_raises(SerialPort::ClosedError) { settings.merge!(retired) { fail "yielded" } }
    expect_raises(SerialPort::ClosedError) { retired.merge!(settings) { fail "yielded" } }
  end

  it "rejects invalid overrides before reading the receiver or allocating a merged copy" do
    current = SerialPort::Port::Config.new(baud_rate: 9600)
    current.read_trace = reads = [] of Symbol
    incoming = SerialPort::Port::Config.new(baud_rate: 4800)
    incoming.parity_override = SerialPort::Parity.new(99)
    before = SerialPort::Port::Config.allocations

    expect_raises(ArgumentError, "Invalid parity") { current.merge(**incoming.to_named_tuple) }
    expect_raises(ArgumentError, "Invalid parity") { current.merge(incoming) }
    SerialPort::Port::Config.allocations.should eq(before)
    reads.should be_empty
  end

  it "validates the whole incoming configuration before overwriting any fields" do
    current = SerialPort::Port::Config.new(baud_rate: 9600)
    current.write_trace = writes = [] of Symbol
    incoming = SerialPort::Port::Config.new(baud_rate: 4800)
    incoming.parity_override = SerialPort::Parity.new(99)

    expect_raises(ArgumentError, "Invalid parity") { current.merge!(incoming) }
    writes.should be_empty
    current.baud_rate.should eq(9600)
  end

  it "validates non-conflicting fields before committing resolved settings" do
    current = SerialPort::Port::Config.new(baud_rate: 9600)
    current.write_trace = writes = [] of Symbol
    incoming = SerialPort::Port::Config.new(baud_rate: 4800)
    incoming.parity_override = SerialPort::Parity.new(99)

    expect_raises(ArgumentError, "Invalid parity") do
      current.merge!(incoming) { |_, _, right| right }
    end
    writes.should be_empty

    current.parity = :odd
    current.merge!(incoming) { |_, left, _| left }
    current.parity.should eq(SerialPort::Parity::Odd)
  end

  it "merges in place and preserves settings omitted by the other config" do
    config = SerialPort::Port::Config.new(baud_rate: 9600)
    overrides = SerialPort::Port::Config.new(data_bits: 8)
    config.merge!(overrides).should be(config)
    config.baud_rate.should eq(9600)
    config.data_bits.should eq(8)
    before = config.to_named_tuple
    config.merge!(config).merge!(SerialPort::Port::Config.new)
    config.to_named_tuple.should eq(before)
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.merge!(SerialPort::Port::Config.new) }
  end

  it "round-trips an independent named tuple including unspecified settings" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :even)
    settings = config.to_named_tuple
    config.baud_rate = 115200
    settings[:baud_rate].should eq(9600)
    settings[:parity].should eq(SerialPort::Parity::Even)
    settings[:xon_xoff].should be_nil
    SerialPort::Port::Config.new(**settings).to_named_tuple.should eq(settings)
  end

  it "returns an independent hash of all settings and preserves zero values when compacted" do
    config = SerialPort::Port::Config.new(baud_rate: 0, parity: :none, xon_xoff: :disabled)
    config.read_trace = reads = [] of Symbol
    values = config.to_h
    reads.should eq(SerialPort::Port::Config::FIELDS.keys.to_a)
    values.keys.should eq(SerialPort::Port::Config::FIELDS.keys.to_a)
    values[:data_bits].should be_nil
    config.baud_rate = 9600
    values.compact.should eq({
      :baud_rate => 0,
      :parity    => SerialPort::Parity::None,
      :xon_xoff  => SerialPort::XonXoff::Disabled,
    })
    values.clear
    config.parity.should eq(SerialPort::Parity::None)
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.to_h }
  end

  it "rejects invalid constructor keywords before requesting a native allocation" do
    before = SerialPort::Port::Config.allocations
    expect_raises(ArgumentError, "Invalid xon_xoff") do
      SerialPort::Port::Config.new(baud_rate: 9600, parity: :none, xon_xoff: :invalid)
    end
    expect_raises(ArgumentError, "Negative baud_rate") do
      SerialPort::Port::Config.new(baud_rate: -1, parity: :invalid)
    end
    SerialPort::Port::Config.allocations.should eq(before)
  end

  it "rejects invalid framing counts before allocation or native writes" do
    config = SerialPort::Port::Config.new(data_bits: 8, stop_bits: 1)
    port = TestPort.new
    port.open
    before = SerialPort::Port::Config.allocations
    {% for field, counts in {data_bits: {0, 4, 9, 264, Int32::MAX}, stop_bits: {0, 3, Int32::MAX}} %}
      {{ counts }}.each do |count|
        expect_raises(ArgumentError, {{ field.stringify }}) { SerialPort::Port::Config.new({{ field.id }}: count) }
        expect_raises(ArgumentError, {{ field.stringify }}) { config.{{ field.id }} = count }
        expect_raises(ArgumentError, {{ field.stringify }}) { port.{{ field.id }} = count }
        expect_raises(ArgumentError, {{ field.stringify }}) { config.merge!({{ field.id }}: count) }
        expect_raises(ArgumentError, {{ field.stringify }}) { config.merge!({{ field.id }}: config.{{ field.id }}) { count } }
      end
    {% end %}
    config.data_bits.should eq(8)
    config.stop_bits.should eq(1)
    SerialPort::Port::Config.allocations.should eq(before)
    port.close
  end

  it "accepts portable framing counts and permits clearing either setting" do
    config = SerialPort::Port::Config.new
    (5..8).each do |count|
      config.data_bits = count
      config.data_bits.should eq(count)
    end
    (1..2).each do |count|
      config.stop_bits = count
      config.stop_bits.should eq(count)
    end
    config.data_bits = nil
    config.stop_bits = nil
    config.data_bits.should be_nil
    config.stop_bits.should be_nil
  end

  it "constructs an independent partial configuration from typed keywords" do
    config = SerialPort::Port::Config.new(
      baud_rate: 115200, data_bits: 8, stop_bits: 1, parity: :none,
      rts: :on, cts: :ignore, dtr: :off, dsr: :ignore, xon_xoff: :in_out,
    )
    config.baud_rate.should eq(115200)
    config.data_bits.should eq(8)
    config.stop_bits.should eq(1)
    config.parity.should eq(SerialPort::Parity::None)
    config.rts.should eq(SerialPort::RTS::On)
    config.cts.should eq(SerialPort::CTS::Ignore)
    config.dtr.should eq(SerialPort::DTR::Off)
    config.dsr.should eq(SerialPort::DSR::Ignore)
    config.xon_xoff.should eq(SerialPort::XonXoff::InOut)
    expect_raises(ArgumentError) { SerialPort::Port::Config.new(baud_rate: 9600, parity: :invalid) }
  end

  it "inspects configuration lifetime without accessing its settings" do
    config = SerialPort::Port::Config.new(baud_rate: 9600)
    config.read_trace = reads = [] of Symbol
    config.inspect.should eq("#<SerialPort::Port::Config finalized=false>")
    config.to_s.should eq(config.inspect)
    reads.should be_empty
    config.finalize
    config.inspect.should eq("#<SerialPort::Port::Config finalized=true>")
    config.to_s.should eq(config.inspect)
  end

  it "initializes unspecified XON/XOFF only on construction, not on partial updates" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, xon_xoff: nil)
    config.xon_xoff.should be_nil
    config.xon_xoff = :in_out
    config.merge!(baud_rate: 4800, xon_xoff: nil)
    config.xon_xoff.should eq(SerialPort::XonXoff::InOut)
    SerialPort::Port::Config.new(xon_xoff: :disabled).xon_xoff.should eq(SerialPort::XonXoff::Disabled)
  end

  it "initializes every unset field even across native allocation reuse" do
    64.times do
      config = SerialPort::Port::Config.new
      {% for field in %w[baud_rate data_bits stop_bits parity rts cts dtr dsr xon_xoff] %}
        config.{{ field.id }}.should be_nil
      {% end %}
      config.xon_xoff = :in_out
    end
    GC.collect
    SerialPort::Port::Config.new.xon_xoff.should be_nil
  end

  it "checks configuration lifetime before validating field assignments" do
    config = SerialPort::Port::Config.new
    config.finalize
    {% for field, definition in SerialPort::Port::Config::FIELDS %}
      {% if definition[:type].id == "Int32" %}
        values = {0, -1, nil}
      {% else %}
        values = {SerialPort::{{ definition[:type] }}.new(0), SerialPort::{{ definition[:type] }}::Invalid, nil}
      {% end %}
      values.each do |value|
        expect_raises(SerialPort::ClosedError) { config.{{ field.id }} = value }
      end
    {% end %}
  end

  it "checks configuration lifetime before validating flow-control presets" do
    config = SerialPort::Port::Config.new
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.flow_control = :none }
    expect_raises(SerialPort::ClosedError) { config.flow_control = SerialPort::FlowControl.new(99) }
  end

  it "rejects negative values and native sentinels before modifying any setting" do
    config = SerialPort::Port::Config.new
    port = TestPort.new
    port.open
    {% for field, definition in SerialPort::Port::Config::FIELDS %}
      {% if definition[:type].id == "Int32" %}
        invalid_values = {-1, -2}
      {% else %}
        invalid_values = {SerialPort::{{ definition[:type] }}::Invalid, SerialPort::{{ definition[:type] }}.new(99)}
      {% end %}
      invalid_values.each do |invalid|
        expect_raises(ArgumentError, {{ field.stringify }}) { config.{{ field.id }} = invalid }
        expect_raises(ArgumentError, {{ field.stringify }}) { port.{{ field.id }} = invalid }
      end
      config.{{ field.id }}.should be_nil
    {% end %}
    config.baud_rate = 1234567
    config.baud_rate.should eq(1234567)
    port.close
  end

  it "preserves configured values after rejected assignments" do
    config = SerialPort::Port::Config.new
    config.baud_rate = 115200
    config.parity = :even

    expect_raises(ArgumentError) { config.baud_rate = -1 }
    config.baud_rate.should eq(115200)
    expect_raises(ArgumentError) { config.parity = :invalid }
    config.parity.should eq(SerialPort::Parity::Even)
    expect_raises(ArgumentError) { config.parity = SerialPort::Parity.new(99) }
    config.parity.should eq(SerialPort::Parity::Even)
  end

  it "rejects an undefined flow-control preset before touching the port or config" do
    config = SerialPort::Port::Config.new
    config.flow_control = :rts_cts
    port = TestPort.new
    port.open
    preset = SerialPort::FlowControl.new(99)
    expect_raises(ArgumentError, "flow_control") { config.flow_control = preset }
    expect_raises(ArgumentError, "flow_control") { port.flow_control = preset }
    config.rts.should eq(SerialPort::RTS::FlowControl)
    port.close
  end

  it "clears every field in place and keeps the allocation reusable" do
    config = SerialPort::Port::Config.new(
      baud_rate: 9600, data_bits: 8, stop_bits: 1, parity: :none,
      rts: :on, cts: :ignore, dtr: :on, dsr: :ignore, xon_xoff: :in_out,
    )
    ptr = config.to_unsafe
    config.clear.should be(config)
    config.empty?.should be_true
    config.clear.should be(config)
    config.to_unsafe.should eq(ptr)
    config.baud_rate = 115200
    config.same_settings?(SerialPort::Port::Config.new(baud_rate: 115200)).should be_true
  end

  it "rejects clearing a finalized config" do
    config = SerialPort::Port::Config.new
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.clear }
  end

  it "clears every explicitly set field with nil and preserves unset fields on copy" do
    config = SerialPort::Port::Config.new
    config.baud_rate = 9600
    config.data_bits = 8
    config.stop_bits = 1
    config.parity = :even
    config.rts = :on
    config.cts = :ignore
    config.dtr = :on
    config.dsr = :ignore
    config.xon_xoff = :in_out
    {% for field in %w[baud_rate data_bits stop_bits parity rts cts dtr dsr xon_xoff] %}
      config.{{ field.id }}.should_not be_nil
      config.{{ field.id }} = nil
      config.{{ field.id }}.should be_nil
    {% end %}
    copy = config.dup
    {% for field in %w[baud_rate data_bits stop_bits parity rts cts dtr dsr xon_xoff] %}
      copy.{{ field.id }}.should be_nil
    {% end %}
    {% for field, definition in SerialPort::Port::Config::FIELDS %}
      SerialPort.check! LibSerialPort.get_config_{{ field.id }}(config, out native_{{ field.id }})
      {% if definition[:type].id == "Int32" %}
        native_{{ field.id }}.should eq(-1)
      {% else %}
        native_{{ field.id }}.value.should eq(-1)
      {% end %}
    {% end %}
  end

  it "retires a finalized configuration exactly once" do
    config = SerialPort::Port::Config.new
    config.finalize
    expect_raises(SerialPort::ClosedError) { config.to_unsafe }
    expect_raises(SerialPort::ClosedError) { config.baud_rate }
    config.finalize
  end

  it "reads each tracked field once when duplicating and rejects a finalized source" do
    original = SerialPort::Port::Config.new(baud_rate: 9600, parity: :none)
    reads = [] of Symbol
    original.read_trace = reads
    original.dup
    reads.should eq(SerialPort::Port::Config::FIELDS.keys.to_a)
    original.finalize
    expect_raises(SerialPort::ClosedError) { original.dup }
  end

  it "duplicates all settings without sharing the allocation" do
    original = SerialPort::Port::Config.new
    original.baud_rate = 9600
    original.data_bits = 8
    original.parity = :odd
    original.stop_bits = 2
    original.flow_control = :rts_cts
    original.dtr = :on
    original.dsr = :ignore
    original.xon_xoff = :in_out
    copy = original.dup
    copy.to_unsafe.should_not eq(original.to_unsafe)
    {% for field in %w[baud_rate data_bits parity stop_bits rts cts dtr dsr xon_xoff] %}
      copy.{{ field.id }}.should eq(original.{{ field.id }})
    {% end %}
    copy.baud_rate = 115200
    original.baud_rate.should eq(9600)
    SerialPort::Port::Config.new.dup.baud_rate.should be_nil
  end

  it "disables existing hardware flow control when the snapshot has the line state" do
    config = SerialPort::Port::Config.new
    config.flow_control = :rts_cts
    config.flow_control = :none
    config.rts.should eq(SerialPort::RTS::On)
    config.cts.should eq(SerialPort::CTS::Ignore)

    config.flow_control = :dtr_dsr
    config.flow_control = :none
    config.dtr.should eq(SerialPort::DTR::On)
    config.dsr.should eq(SerialPort::DSR::Ignore)

    partial = SerialPort::Port::Config.new
    partial.flow_control = :none
    partial.rts.should be_nil
    partial.dtr.should be_nil
  end

  it "round trips settings and accepts symbol literals and enums" do
    config = SerialPort::Port::Config.new
    [9600, 115200, 230400].each do |rate|
      config.baud_rate = rate
      config.baud_rate.should eq(rate)
    end
    config.data_bits = 8
    config.data_bits.should eq(8)
    config.stop_bits = 1
    config.stop_bits.should eq(1)
    config.parity = :even
    config.parity.should eq(SerialPort::Parity::Even)
    config.parity = SerialPort::Parity::Odd
    config.parity.should eq(SerialPort::Parity::Odd)
    config.flow_control = :rts_cts
    config.rts.should eq(SerialPort::RTS::FlowControl)
    config.cts.should eq(SerialPort::CTS::FlowControl)
  end
end
