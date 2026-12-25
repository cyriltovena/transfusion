#pragma once
#include <stdint.h>
#include <stdbool.h>

// Value types shared with Flow and Script in Blood.
typedef struct {
    uint64_t response, http, retry, source, installed, restarted;
} TFScript;
typedef struct {
    uint64_t token, code, source, percent, http, delay, pending, serial;
    double deadline;
    bool automatic, offline;
    TFScript plan;
} TFFlow;
