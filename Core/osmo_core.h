// Receive-only client for the DJI Osmo (X3) live view: UDT on UDP 9000,
// H.264 Annex-B in, one AVCC access unit per callback out.
// It never sends a DUML command to the camera.
#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

enum {
    OSMO_CONNECTING = 0,
    OSMO_NO_WIFI = 1,      // no local address in the camera's subnet
    OSMO_WAITING_KEY = 2,  // connected, waiting for the first key frame
    OSMO_LIVE = 3,
    OSMO_LOST = 4          // detail holds the real error; reconnects by itself
};

typedef struct osmo_client osmo_client;

// Both callbacks run on the client's own thread.
typedef void (*osmo_status_cb)(void *ctx, int state, const char *detail);
typedef void (*osmo_frame_cb)(void *ctx, const uint8_t *avcc, size_t avcc_len,
                              const uint8_t *sps, size_t sps_len,
                              const uint8_t *pps, size_t pps_len, int is_key);

osmo_client *osmo_start(const char *ip, int port, osmo_status_cb on_status,
                        osmo_frame_cb on_frame, void *ctx);
// Blocks until the thread has ended (up to ~3 s while connecting).
// No callback runs after it returns.
void osmo_stop(osmo_client *client);

#ifdef __cplusplus
}
#endif
