"""Inject realloc failure into the Windows write-buffer allocation block.

Compile the block from the supplied libserialport source against a tiny
stand-in for its enclosing function, without requiring Windows or serial
hardware. This checks ownership bookkeeping, not Windows driver behavior.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

source = (Path(sys.argv[1]) / "serialport.c").read_text()
allocation = source.split("/* Allocate write buffer for 50ms of data at baud rate. */", 1)[1]
allocation = allocation.split("\n\t}\n\n\tif (config->bits", 1)[0]

probe = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define max(a,b) ((a) > (b) ? (a) : (b))
#define SP_ERR_MEM -3
#define RETURN_ERROR(err, msg) return (err)
#define CHECK(test) do { if (!(test)) { fprintf(stderr, "Failed: %s\n", #test); return 1; } } while (0)

typedef uint32_t DWORD;
typedef unsigned char BYTE;

struct sp_port { DWORD write_buf_size; BYTE *write_buf; };
struct sp_port_config { int baudrate; };
static int fail_allocation = 0;
static void *test_realloc(void *ptr, size_t size) {
    return fail_allocation ? NULL : realloc(ptr, size);
}

static int allocate(struct sp_port *port, const struct sp_port_config *config) {
    BYTE *new_buf;
#define realloc test_realloc
""" + allocation + r"""
#undef realloc
    return 0;
}

int main(void) {
    struct sp_port port = {.write_buf_size = 60, .write_buf = malloc(60)};
    CHECK(port.write_buf);
    struct sp_port_config config = {.baudrate = 19200};
    BYTE *old = port.write_buf;
    old[0] = 42;
    fail_allocation = 1;
    CHECK(allocate(&port, &config) == SP_ERR_MEM);
    CHECK(port.write_buf == old);
    CHECK(port.write_buf_size == 60);
    CHECK(port.write_buf[0] == 42);
    fail_allocation = 0;
    CHECK(allocate(&port, &config) == 0);
    CHECK(port.write_buf_size == 120);
    CHECK(port.write_buf[0] == 42);
    free(port.write_buf);
    return 0;
}
"""

with tempfile.TemporaryDirectory() as directory:
    binary = Path(directory) / "probe"
    subprocess.run([os.environ.get("CC", "cc"), "-std=c99", "-x", "c", "-", "-o", str(binary)],
                   input=probe, text=True, check=True)
    subprocess.run([str(binary)], check=True)
