{% if flag?(:unix) %}
  module SerialPort
    private lib LibPoll
      # nfds_t is unsigned long on glibc, musl and Solaris; unsigned int
      # on Darwin, the BSDs and Android (Bionic).
      {% if flag?(:solaris) || (flag?(:linux) && !flag?(:android)) %}
        alias Count = LibC::ULong
      {% else %}
        alias Count = LibC::UInt
      {% end %}

      struct Descriptor
        fd : LibC::Int
        events : LibC::Short
        revents : LibC::Short
      end

      POLLIN  = 0x01_i16
      POLLOUT = 0x04_i16
      POLLERR  = 0x08_i16
      POLLHUP  = 0x10_i16
      POLLNVAL = 0x20_i16

      fun poll(fds : Descriptor*, count : Count, timeout : LibC::Int) : LibC::Int
    end
  end
{% end %}
