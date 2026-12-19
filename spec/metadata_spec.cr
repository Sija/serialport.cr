require "./spec_helper"

private class MetadataPort < TestPort
  property transport : SerialPort::Transport = :usb
  property location_code : SerialPort::ReturnCode = :ok
  property ids_code : SerialPort::ReturnCode = :ok
  getter location_queries = 0
  getter ids_queries = 0

  private def native_usb_location(bus : Int32*, address : Int32*) : SerialPort::ReturnCode
    @location_queries += 1
    if location_code.ok?
      bus.value = 1
      address.value = 4
    end
    location_code
  end

  private def native_usb_ids(vendor_id : Int32*, product_id : Int32*) : SerialPort::ReturnCode
    @ids_queries += 1
    if ids_code.ok?
      vendor_id.value = 0x0403
      product_id.value = 0x6001
    end
    ids_code
  end
end

describe SerialPort::Port do
  it "returns named USB metadata for a USB port" do
    port = MetadataPort.new
    port.usb_location.should eq({bus: 1, address: 4})
    port.usb_ids.should eq({vendor_id: 0x0403, product_id: 0x6001})
    port.location_queries.should eq(1)
    port.ids_queries.should eq(1)
  end

  it "avoids requesting USB metadata on non-USB transports" do
    port = MetadataPort.new
    {SerialPort::Transport::Native, SerialPort::Transport::Bluetooth}.each do |transport|
      port.transport = transport
      port.usb_location.should be_nil
      port.usb_ids.should be_nil
    end
    port.location_queries.should eq(0)
    port.ids_queries.should eq(0)
  end

  it "returns nil only for the unavailable USB metadata" do
    port = MetadataPort.new
    port.location_code = :err_supp
    port.usb_location.should be_nil
    port.usb_ids.should eq({vendor_id: 0x0403, product_id: 0x6001})

    port.location_code = :ok
    port.ids_code = :err_supp
    port.usb_location.should eq({bus: 1, address: 4})
    port.usb_ids.should be_nil
  end

  it "preserves unexpected native USB metadata errors" do
    port = MetadataPort.new
    port.location_code = :err_arg
    port.ids_code = :err_mem

    error = expect_raises(SerialPort::InvalidArgumentError) { port.usb_location }
    error.return_code.should eq(SerialPort::ReturnCode::ErrArg)
    error = expect_raises(SerialPort::MemoryAllocationError) { port.usb_ids }
    error.return_code.should eq(SerialPort::ReturnCode::ErrMem)
  end
end
