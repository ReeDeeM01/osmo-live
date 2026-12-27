// DUML control client: Osmo handle, TCP 5678.
//
// Only commands on a fixed allow list (camera and gimbal, all checked on a real
// X3) can be sent. Nothing can reach the Wi-Fi module, firmware or card format.
#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

enum { OSMO_CTL_OFFLINE = 0, OSMO_CTL_ONLINE = 1 };
enum { OSMO_MOVE_RUNNING = 0, OSMO_MOVE_DONE = 1, OSMO_MOVE_ABORTED = 2 };
enum { OSMO_CURVE_LINEAR = 0, OSMO_CURVE_SMOOTH = 1 };

typedef struct osmo_ctl osmo_ctl;

// Callbacks run on the client's own thread.
typedef void (*osmo_ctl_status_cb)(void *ctx, int state, const char *detail);
typedef void (*osmo_ctl_packet_cb)(void *ctx, int src, int cmdset, int cmd, int is_reply,
                                   int seq, const uint8_t *data, size_t len);
typedef void (*osmo_ctl_move_cb)(void *ctx, int move_id, int state, const char *detail);

osmo_ctl *osmo_ctl_start(const char *ip, int port, osmo_ctl_status_cb, osmo_ctl_packet_cb,
                         osmo_ctl_move_cb, void *ctx);
// Stops the gimbal, closes and joins. No callback runs after it returns.
void osmo_ctl_stop(osmo_ctl *);

// Returns the sequence number (the reply carries the same one) or -1 when
// offline or when the command is not allowed.
int osmo_ctl_send(osmo_ctl *, int dst, int cmdset, int cmd, const uint8_t *data, size_t len);

// Gimbal speed in 0.1 degree/s, along the camera's own horizontal and vertical
// axes (telemetry signs). Must be refreshed: it falls back to zero after 0.35 s.
void osmo_ctl_speed(osmo_ctl *, int yaw, int pitch);
void osmo_ctl_center(osmo_ctl *);

// How the gimbal follows the handle: speed 0-100, deadband 0-90 degrees,
// acceleration 0-30, the same on yaw and pitch. profile < 0 keeps the current one.
// Returns the sequence number or -1. The values in use come back in push 04/24.
int osmo_ctl_follow(osmo_ctl *, int profile, int speed, int deadband, int accel);

// Moves from the current position to a target (0.1 degree, telemetry frame) in
// the given time, following the curve. duration <= 0: as fast as allowed.
// Returns a move id, or -1 without fresh attitude telemetry.
int osmo_ctl_move(osmo_ctl *, int yaw, int pitch, double seconds, int curve);
void osmo_ctl_halt(osmo_ctl *);

#ifdef __cplusplus
}
#endif
