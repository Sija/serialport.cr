require "../../src/serialport"

lib InterruptProbe
  fun start_interrupts
  fun interrupted_poll(ms : Int32) : Int32
  fun interruption_count : Int32
end

InterruptProbe.start_interrupts
last = Int32::MAX
elapsed = Time.measure do
  SerialPort::EventWait.poll_until_ready(SerialPort::Deadline.new(150.milliseconds)) do |timeout_ms|
    raise "Timeout increased" if timeout_ms > last
    last = timeout_ms
    InterruptProbe.interrupted_poll(timeout_ms)
  end
end
raise "Expected repeated interruptions" unless InterruptProbe.interruption_count >= 2
raise "Timeout restarted" unless last < 150
raise "Unexpected wait duration: #{elapsed}" unless 150.milliseconds <= elapsed < 2.seconds
