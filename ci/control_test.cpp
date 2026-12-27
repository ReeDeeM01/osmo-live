// usage: control_test <port>   (against ci/fake_handle.py)
#include "osmo_control.h"
#include <atomic>
#include <chrono>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <thread>
static std::atomic<int> online{0}, yaw{0}, pitch{0}, done{-1}, reply{-1}, fails{0}, follow{-1};
static void ms(int n) { std::this_thread::sleep_for(std::chrono::milliseconds(n)); }
static void check(const char *n, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", n); fflush(stdout); fails += !ok; }
int main(int, char **v) {
    auto *c = osmo_ctl_start("127.0.0.1", atoi(v[1]),
        [](void *, int s, const char *d) { online = s; printf("status %d %s\n", s, d); },
        [](void *, int src, int set, int cmd, int r, int seq, const uint8_t *d, size_t n) {
            if (src == 4 && set == 4 && cmd == 5 && n >= 6) { pitch = (int16_t)(d[0] | d[1] << 8); yaw = (int16_t)(d[4] | d[5] << 8); }
            if (src == 4 && set == 4 && cmd == 0x24)
                for (size_t i = 0; i + 4 <= n && d[i + 1] > 0; i += 2 + d[i + 1]) if (d[i] == 2) follow = d[i + 2];
            if (r) reply = seq; },
        [](void *, int id, int s, const char *d) { printf("move %d state %d %s\n", id, s, d); done = s; }, nullptr);
    for (int i = 0; i < 40 && !online; ++i) ms(100);
    ms(400);
    check("online", online == 1);
    uint8_t iso = 5;
    int q = osmo_ctl_send(c, 1, 2, 0x2A, &iso, 1); ms(300);
    check("ISO set acknowledged", q >= 0 && reply == q);
    check("format card blocked", osmo_ctl_send(c, 1, 2, 0x72, &iso, 1) == -1);
    check("wifi module blocked", osmo_ctl_send(c, 7, 7, 0x2C, nullptr, 0) == -1);
    check("raw gimbal blocked", osmo_ctl_send(c, 4, 4, 0x0D, nullptr, 0) == -1);
    ms(1000);
    check("follow report", follow == 100);
    check("follow out of range refused", osmo_ctl_follow(c, -1, 101, 0, 5) == -1 && osmo_ctl_follow(c, -1, 20, 0, 31) == -1);
    q = osmo_ctl_follow(c, -1, 20, 3, 5); ms(1500);
    check("follow set and read back", q >= 0 && reply == q && follow == 20);
    osmo_ctl_speed(c, 100, 50); ms(1200);
    int y = yaw, p = pitch; ms(500);
    check("joystick moves both axes, right signs", y > 10 && p > 5);
    check("dead man stop", abs(yaw - y) <= 2 && abs(pitch - p) <= 2);
    auto t0 = std::chrono::steady_clock::now();
    check("move accepted", osmo_ctl_move(c, 300, -150, 3, OSMO_CURVE_SMOOTH) > 0);
    check("second move refused", osmo_ctl_move(c, 0, 0, 3, OSMO_CURVE_SMOOTH) == -1);
    while (done < 0) ms(20);
    double t = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
    printf("arrived yaw %d pitch %d after %.2f s\n", (int)yaw, (int)pitch, t);
    check("A-B reaches target on time", done == OSMO_MOVE_DONE && abs(yaw - 300) <= 5 && abs(pitch + 150) <= 5 && t < 4.2);
    done = -1; osmo_ctl_move(c, 0, 0, 5, OSMO_CURVE_LINEAR); ms(1000); osmo_ctl_halt(c); ms(200); y = yaw; ms(400);
    check("halt stops the move", done == OSMO_MOVE_ABORTED && abs(yaw - y) <= 2);
    osmo_ctl_center(c); ms(400);
    check("centre", yaw == 0 && pitch == 0);
    osmo_ctl_stop(c);
    printf("%d failures\n", (int)fails);
    return fails ? 1 : 0;
}
