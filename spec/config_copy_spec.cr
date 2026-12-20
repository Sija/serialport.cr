require "./spec_helper"

private class NamedConfig < SerialPort::Port::Config
  def initialize(@label : String)
    super(baud_rate: 9600, parity: :odd)
  end
end

describe SerialPort::Port::Config do
  it "exposes an independent settings snapshot with a reusable value type" do
    config = SerialPort::Port::Config.new(baud_rate: 9600, parity: :odd)
    settings : SerialPort::Port::Config::Settings = config.to_named_tuple
    config.clear

    settings.keys.should eq(SerialPort::Port::Config::FIELDS.keys)
    settings[:baud_rate].should eq(9600)
    settings[:parity].should eq(SerialPort::Parity::Odd)
    settings[:stop_bits].should be_nil
    SerialPort::Port::Config.new(**settings).to_named_tuple.should eq(settings)
  end

  it "copies settings independently of subclass constructors" do
    settings : SerialPort::Port::Config = NamedConfig.new("custom")
    other = SerialPort::Port::Config.new(stop_bits: 2)

    copies = [
      settings.dup,
      settings.with,
      settings.with(&.stop_bits=(2)),
      settings.merge(other),
      settings.merge(stop_bits: 2),
      settings.merge(other) { |_, _, incoming| incoming },
      settings.merge(stop_bits: 2) { |_, _, incoming| incoming },
    ]

    copies.each_with_index do |copy, index|
      copy.class.should eq(SerialPort::Port::Config)
      copy.to_unsafe.should_not eq(settings.to_unsafe)
      copy.matches?(baud_rate: 9600, parity: :odd).should be_true
      copy.stop_bits.should eq(index < 2 ? nil : 2)
      copy.baud_rate = 4800
    end
    settings.baud_rate.should eq(9600)
    settings.stop_bits.should be_nil

    # Even plain configurations may be used through a polymorphic reference.
    # Defining an unrelated subclass must not affect those copies.
    [SerialPort::Port::Config.new(baud_rate: 115200), settings].each do |original|
      original.dup.same_settings?(original).should be_true
    end
  end
end
