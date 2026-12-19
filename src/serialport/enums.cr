module SerialPort
  # Result returned by libserialport. Exposed by `NativeError#return_code`.
  alias ReturnCode = LibSerialPort::Return
  # Open modes: `:read`, `:write` or `:read_write`.
  alias Mode = LibSerialPort::Mode
  # Combine `RxReady`, `TxReady` and `Error` with `|` or `Event.flags(RxReady, Error)`.
  alias Event = LibSerialPort::Event
  # Queues to discard: `:input`, `:output` or `:both`.
  alias Buffer = LibSerialPort::Buffer
  # Parity settings: `:none`, `:odd`, `:even`, `:mark` or `:space`.
  alias Parity = LibSerialPort::Parity
  # Request to send: `:off`, `:on` or `:flow_control`.
  alias RTS = LibSerialPort::RTS
  # Clear to send: `:ignore` or `:flow_control`.
  alias CTS = LibSerialPort::CTS
  # Data terminal ready: `:off`, `:on` or `:flow_control`.
  alias DTR = LibSerialPort::DTR
  # Data set ready: `:ignore` or `:flow_control`.
  alias DSR = LibSerialPort::DSR
  # Software flow control: `:disabled`, `:in`, `:out` or `:in_out`.
  alias XonXoff = LibSerialPort::XonXoff
  # Presets: `:none`, `:xon_xoff`, `:rts_cts` or `:dtr_dsr`.
  alias FlowControl = LibSerialPort::FlowControl
  # Input signal flags: `Cts`, `Dsr`, `Dcd` and `Ri`.
  alias Signal = LibSerialPort::Signal
  # Port transport: `Native`, `Usb` or `Bluetooth`.
  alias Transport = LibSerialPort::Transport
end
