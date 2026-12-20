/* Exercise native configuration against real terminal attributes. PTYs do not
 * support modem control or termiox, so substitute only those operations. */
#ifdef __linux__
#define _XOPEN_SOURCE 600
#endif
#include "config.h"
#include <stdbool.h>
#include "libserialport.h"
#include "libserialport_internal.h"
#include "check.h"

static int modem_ioctl(int fd, unsigned long request, ...)
{
    (void) fd;
    CHECK(request == TIOCMBIS || request == TIOCMBIC);
    return 0;
}

#undef USE_TERMIOX
#define ioctl modem_ioctl
#include "serialport.c"
#undef ioctl

static void check_flow(int fd, struct port_data *data, bool enabled)
{
    struct termios actual;
    CHECK(tcgetattr(fd, &actual) == 0);
    CHECK(!!(actual.c_cflag & CRTSCTS) == enabled);
    CHECK(actual.c_iflag == data->term.c_iflag);
}

static void test_paired_flow(struct sp_port *port, struct sp_port_config *config)
{
    struct port_data data = {0};
    CHECK(tcgetattr(port->fd, &data.term) == 0);
    data.term.c_cflag &= ~CRTSCTS;
    CHECK(tcsetattr(port->fd, TCSANOW, &data.term) == 0);
    tcflag_t input_flags = data.term.c_iflag;

    config->rts = SP_RTS_FLOW_CONTROL;
    config->cts = SP_CTS_FLOW_CONTROL;
    CHECK(set_config(port, &data, config) == SP_OK);
    check_flow(port->fd, &data, true);

    config->rts = SP_RTS_INVALID;
    CHECK(set_config(port, &data, config) == SP_OK);
    check_flow(port->fd, &data, true);

    config->cts = SP_CTS_IGNORE;
    CHECK(set_config(port, &data, config) == SP_ERR_SUPP);
    check_flow(port->fd, &data, true);

    config->rts = SP_RTS_OFF;
    CHECK(set_config(port, &data, config) == SP_OK);
    check_flow(port->fd, &data, false);
    CHECK(data.term.c_iflag == input_flags);

    config->rts = SP_RTS_FLOW_CONTROL;
    config->cts = SP_CTS_INVALID;
    CHECK(set_config(port, &data, config) == SP_ERR_SUPP);
    check_flow(port->fd, &data, false);
}

static void test_asymmetric_flow(struct sp_port *port, struct sp_port_config *config)
{
    struct port_data data = {.termiox_supported = 1, .dtr_flow = 1, .dsr_flow = 1};
    CHECK(tcgetattr(port->fd, &data.term) == 0);
    /* CRTSCTS itself enables both lines even if termiox flags are clear. */
    data.term.c_cflag |= CRTSCTS;
    CHECK(tcsetattr(port->fd, TCSANOW, &data.term) == 0);
    tcflag_t input_flags = data.term.c_iflag;

    config->rts = SP_RTS_INVALID;
    config->cts = SP_CTS_IGNORE;
    config->dsr = SP_DSR_IGNORE;
    CHECK(set_config(port, &data, config) == SP_OK);
    CHECK(data.rts_flow && !data.cts_flow);
    CHECK(data.dtr_flow && !data.dsr_flow);
    check_flow(port->fd, &data, false);

    data.rts_flow = data.dtr_flow = 0;
    data.cts_flow = data.dsr_flow = 1;
    config->cts = SP_CTS_INVALID;
    config->dsr = SP_DSR_INVALID;
    config->rts = SP_RTS_FLOW_CONTROL;
    config->dtr = SP_DTR_FLOW_CONTROL;
    CHECK(set_config(port, &data, config) == SP_OK);
    CHECK(data.rts_flow && data.cts_flow);
    CHECK(data.dtr_flow && data.dsr_flow);
    check_flow(port->fd, &data, true);
    CHECK(data.term.c_iflag == input_flags);
}

int main(void)
{
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    CHECK(master >= 0);
    CHECK(grantpt(master) == 0);
    CHECK(unlockpt(master) == 0);
    char *name = ptsname(master);
    CHECK(name != NULL);
    int slave = open(name, O_RDWR | O_NOCTTY);
    CHECK(slave >= 0);
    struct sp_port port = {.name = name, .fd = slave};

    struct sp_port_config *config;
    CHECK(sp_new_config(&config) == SP_OK);
    config->xon_xoff = SP_XONXOFF_INVALID; /* 0.1.1 allocation leaves this unset. */
    test_paired_flow(&port, config);
    test_asymmetric_flow(&port, config);

    sp_free_config(config);
    close(slave);
    close(master);
    return 0;
}
