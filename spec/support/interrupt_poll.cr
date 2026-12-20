require "../../src/serialport"

lib InterruptProbe
  fun start_interrupts(indefinite : Int32)
  fun interrupted_poll(ms : Int32) : Int32
  fun finish_interrupts : Int32
end

InterruptProbe.start_interrupts(1)
SerialPort::EventWait.poll_until_ready(nil) do |timeout_ms|
  raise "Expected indefinite interval" unless timeout_ms == -1
  InterruptProbe.interrupted_poll(timeout_ms)
end

raise "Expected repeated interruptions of indefinite poll" unless InterruptProbe.finish_interrupts >= 2

InterruptProbe.start_interrupts(0)
last = Int32::MAX
elapsed = Time.measure do
  SerialPort::EventWait.poll_until_ready(SerialPort::Deadline.new(150.milliseconds)) do |timeout_ms|
    raise "Timeout increased" if timeout_ms > last
    last = timeout_ms
    InterruptProbe.interrupted_poll(timeout_ms)
  end
end

raise "Expected repeated interruptions" unless InterruptProbe.finish_interrupts >= 2
raise "Timeout restarted" unless last < 150
raise "Unexpected wait duration: #{elapsed}" unless 150.milliseconds <= elapsed < 2.seconds
