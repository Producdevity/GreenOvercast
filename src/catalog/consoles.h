#ifndef GREENOVERCAST_CONSOLES_H
#define GREENOVERCAST_CONSOLES_H

#include <stddef.h>

#include "handheld_ui.h"
#include "xbox_auth.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char device_name[128];
    char server_id[64];
    char power_state[32];
} GoConsole;

/* Returns the number of consoles, 0 when home streaming is unavailable, -1 on failure. */
int go_consoles_fetch(GoXboxAuth* auth, GoHandheldUi* ui, GoConsole* out, size_t capacity);

#ifdef __cplusplus
}
#endif

#endif
