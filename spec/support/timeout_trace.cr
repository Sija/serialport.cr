require "../spec_helper"

module SerialPort::Timeout
  class_getter conversions = 0

  def self.transfer_ms(timeout : Time::Span?) : UInt32
    @@conversions += 1
    previous_def
  end
end
