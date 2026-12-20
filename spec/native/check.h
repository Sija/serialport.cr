#ifndef SERIALPORT_NATIVE_CHECK_H
#define SERIALPORT_NATIVE_CHECK_H

#include <stdio.h>
#include <stdlib.h>

/* Evaluate the operation and report failures even with NDEBUG defined. */
#define CHECK(expression) do { \
    if (!(expression)) { \
        fprintf(stderr, "%s:%d: %s failed\n", __FILE__, __LINE__, #expression); \
        exit(EXIT_FAILURE); \
    } \
} while (0)

#endif
