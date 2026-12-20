module SerialPort
  # Observed events returned by `Port#wait_result` and `EventSet#wait_result`.
  # Status is a snapshot, not a guarantee of success for the next operation.
  # A hangup or device error can accompany readiness and can occur even if
  # not explicitly requested. Unlike an `Event` registration mask, this
  # mask can include `Hangup`.
  @[Flags]
  enum WaitStatus
    RxReady
    TxReady
    Error
    Hangup

    # Whether a finite wait expired without observing an event.
    def timeout? : Bool
      none?
    end
  end
end
