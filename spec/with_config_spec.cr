require "./support/config_trace"

private class SnapshotReadPort < TestPort
  getter snapshot : SerialPort::Port::Config?
  property result = SerialPort::ReturnCode::Ok

  private def native_read_config(config : SerialPort::Port::Config)
    @snapshot = config
    result
  end
end

describe SerialPort::Port, "#read_config" do
  it "releases a failed snapshot before propagating the native error" do
    port = SnapshotReadPort.new
    port.open
    port.result = SerialPort::ReturnCode::ErrSupp
    expect_raises(SerialPort::NotSupportedError) { port.read_config }
    failed = port.snapshot.should_not(be_nil)
    expect_raises(SerialPort::ClosedError) { failed.to_unsafe }

    port.result = SerialPort::ReturnCode::Ok
    snapshot = port.read_config
    snapshot.should be(port.snapshot)
    snapshot.to_unsafe.null?.should be_false
    port.close
  end
end
