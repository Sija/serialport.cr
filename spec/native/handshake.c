/* Exercise the static termiox update path even on machines without termiox.
 * The invalid fd stops set_config at tcsetattr, after the flags are computed. */
#include "serialport.c"
#include <assert.h>

int main(void)
{
    struct sp_port port = {.name = "test", .fd = -1};
    struct sp_port_config *config;
    assert(sp_new_config(&config) == SP_OK);

    struct port_data data = {.termiox_supported = 1, .rts_flow = 1,
        .cts_flow = 1, .dtr_flow = 1, .dsr_flow = 1};
    config->cts = SP_CTS_IGNORE;
    config->dsr = SP_DSR_IGNORE;
    assert(set_config(&port, &data, config) == SP_ERR_FAIL);
    assert(data.rts_flow && !data.cts_flow);
    assert(data.dtr_flow && !data.dsr_flow);

    data.rts_flow = data.dtr_flow = 0;
    data.cts_flow = data.dsr_flow = 1;
    config->cts = SP_CTS_INVALID;
    config->dsr = SP_DSR_INVALID;
    config->rts = SP_RTS_FLOW_CONTROL;
    config->dtr = SP_DTR_FLOW_CONTROL;
    assert(set_config(&port, &data, config) == SP_ERR_FAIL);
    assert(data.rts_flow && data.cts_flow);
    assert(data.dtr_flow && data.dsr_flow);

    sp_free_config(config);
    return 0;
}
