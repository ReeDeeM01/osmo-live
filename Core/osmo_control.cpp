#include "osmo_control.h"
#include "duml_tables.h"
#include "net_util.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <mutex>
#include <string.h>
#include <string>
#include <thread>
#include <vector>

#ifdef _WIN32
static void close_fd(int s) { closesocket(s); }
static void set_blocking(int s, bool on) { u_long v = !on; ioctlsocket(s, FIONBIO, &v); }
static std::string net_error() { return "error " + std::to_string(WSAGetLastError()); }
#else
#include <errno.h>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <sys/select.h>
#include <unistd.h>
static void close_fd(int s) { close(s); }
static void set_blocking(int s, bool on) {
    int f = fcntl(s, F_GETFL);
    fcntl(s, F_SETFL, on ? f & ~O_NONBLOCK : f | O_NONBLOCK);
}
static std::string net_error() { return strerror(errno); }
#endif

using Clock = std::chrono::steady_clock;

namespace {

constexpr int kCamera = 1, kApp = 2, kGimbal = 4;
constexpr double kMaxSpeed = 300;     // 30 degrees/s
constexpr double kTelemetryMax = 0.6;  // s without attitude before a move aborts

bool allowed(int dst, int set, int cmd) {
    if (dst != kCamera || set != 2) return false;  // the gimbal has its own functions
    switch (cmd) {
    case 0x01: case 0x02: case 0x10: case 0x18: case 0x1E: case 0x22: case 0x28:
    case 0x2A: case 0x2C: case 0x2E: case 0x38: case 0x3A: case 0x3C: case 0x42: case 0x68:  // set
    case 0x11: case 0x19: case 0x1F: case 0x23: case 0x29: case 0x2B: case 0x2D:
    case 0x2F: case 0x43: case 0x69:  // get
        return true;
    }
    return false;
}

double since(Clock::time_point t) { return std::chrono::duration<double>(Clock::now() - t).count(); }

std::vector<uint8_t> build(int dst, int set, int cmd, const uint8_t *data, size_t len, int seq, bool ack) {
    size_t n = 13 + len;
    std::vector<uint8_t> b(n);
    b[0] = 0x55;
    b[1] = (uint8_t)n;
    b[2] = (uint8_t)(n >> 8 | 4);
    uint8_t c8 = 0x77;
    for (int i = 0; i < 3; ++i) c8 = kCrc8[b[i] ^ c8];
    b[3] = c8;
    b[4] = kApp;
    b[5] = (uint8_t)dst;
    b[6] = (uint8_t)seq;
    b[7] = (uint8_t)(seq >> 8);
    b[8] = ack ? 0x40 : 0;
    b[9] = (uint8_t)set;
    b[10] = (uint8_t)cmd;
    if (len) memcpy(&b[11], data, len);
    uint16_t c = 0x3692;
    for (size_t i = 0; i < n - 2; ++i) c = (uint16_t)(c >> 8 ^ kCrc16[(c ^ b[i]) & 0xFF]);
    b[n - 2] = (uint8_t)c;
    b[n - 1] = (uint8_t)(c >> 8);
    return b;
}

int clamp_speed(double v) { return (int)std::lround(std::max(-kMaxSpeed, std::min(kMaxSpeed, v))); }

}  // namespace

struct osmo_ctl {
    std::string ip;
    int port;
    osmo_ctl_status_cb on_status;
    osmo_ctl_packet_cb on_packet;
    osmo_ctl_move_cb on_move;
    void *ctx;
    std::atomic<bool> stop{false};
    std::thread thread;

    std::mutex m;  // guards everything below
    int fd = -1;
    int seq = 0;
    bool have_attitude = false;
    double yaw = 0, pitch = 0;
    Clock::time_point attitude_at{};
    double joy_yaw = 0, joy_pitch = 0;
    Clock::time_point joy_at{};
    bool moving = false, spinning = false;
    int move_id = 0, curve = 0, settle = 0;
    double from_yaw = 0, from_pitch = 0, to_yaw = 0, to_pitch = 0, duration = 0;
    Clock::time_point move_at{};

    int transmit(int dst, int set, int cmd, const uint8_t *d, size_t n, bool ack) {  // m held
        if (fd < 0) return -1;
        seq = (seq + 1) & 0xFFFF;
        auto b = build(dst, set, cmd, d, n, seq, ack);
        for (size_t off = 0; off < b.size();) {
            int r = (int)send(fd, (const char *)b.data() + off, (int)(b.size() - off), 0);
            if (r <= 0) return -1;  // the reader notices the dead socket
            off += (size_t)r;
        }
        return seq;
    }

    // Telemetry signs in; the pitch speed command has the opposite sign.
    void speed(double y, double p) {  // m held
        int16_t v[3] = {(int16_t)clamp_speed(y), 0, (int16_t)-clamp_speed(p)};
        uint8_t d[7];
        for (int i = 0; i < 3; ++i) {
            d[2 * i] = (uint8_t)v[i];
            d[2 * i + 1] = (uint8_t)((uint16_t)v[i] >> 8);
        }
        d[6] = 0x80;
        transmit(kGimbal, 4, 0x0C, d, sizeof d, false);
        spinning = v[0] || v[2];
    }

    // Runs at 20 Hz. Returns a finished move's state, or -1.
    int gimbal_tick(std::string &why) {  // m held
        if (moving) {
            if (!have_attitude || since(attitude_at) > kTelemetryMax) {
                moving = false;
                speed(0, 0);
                why = "no gimbal position";
                return OSMO_MOVE_ABORTED;
            }
            double t = since(move_at), ty = to_yaw, tp = to_pitch, vy = 0, vp = 0;
            if (duration > 0 && t < duration) {
                double x = t / duration, s = x, ds = 1;
                if (curve == OSMO_CURVE_SMOOTH) {  // quintic: zero speed and acceleration at both ends
                    s = x * x * x * (10 + x * (-15 + 6 * x));
                    ds = 30 * x * x * (1 - x) * (1 - x);
                }
                ty = from_yaw + (to_yaw - from_yaw) * s;
                tp = from_pitch + (to_pitch - from_pitch) * s;
                vy = (to_yaw - from_yaw) * ds / duration;
                vp = (to_pitch - from_pitch) * ds / duration;
            }
            // Compare with where the gimbal is now, not at the last 10 Hz report.
            double ey = ty - yaw, ep = tp - pitch;
            if (t >= duration) {
                settle = std::fabs(ey) <= 4 && std::fabs(ep) <= 4 ? settle + 1 : 0;
                if (settle >= 5) {
                    moving = false;
                    speed(0, 0);
                    return OSMO_MOVE_DONE;
                }
                if (t > duration + 20) {
                    moving = false;
                    speed(0, 0);
                    why = "target not reached (gimbal limit?)";
                    return OSMO_MOVE_ABORTED;
                }
            }
            speed(vy + 2.0 * ey, vp + 2.0 * ep);
        } else if (since(joy_at) < 0.35 && (joy_yaw != 0 || joy_pitch != 0)) {
            speed(joy_yaw, joy_pitch);
        } else if (spinning) {
            speed(0, 0);
        }
        return -1;
    }

    int open_socket(std::string &why) {
        sockaddr_in peer{}, local{};
        peer.sin_family = local.sin_family = AF_INET;
        peer.sin_port = htons((uint16_t)port);
        if (inet_pton(AF_INET, ip.c_str(), &peer.sin_addr) != 1) { why = "bad address"; return -1; }
        if (!osmo_local_address(peer.sin_addr, &local.sin_addr)) { why = "no wifi"; return -1; }
        int s = (int)socket(AF_INET, SOCK_STREAM, 0);
        if (s < 0) { why = net_error(); return -1; }
        int one = 1;
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, sizeof one);
#ifdef SO_NOSIGPIPE
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
        if (bind(s, (sockaddr *)&local, sizeof local) != 0) { why = net_error(); close_fd(s); return -1; }
        set_blocking(s, false);
        connect(s, (sockaddr *)&peer, sizeof peer);
        fd_set w, e;
        FD_ZERO(&w); FD_SET(s, &w);
        FD_ZERO(&e); FD_SET(s, &e);
        timeval tv{3, 0};
        int r = select(s + 1, nullptr, &w, &e, &tv);
        int err = 0;
        socklen_t l = sizeof err;
        getsockopt(s, SOL_SOCKET, SO_ERROR, (char *)&err, &l);
        if (r <= 0 || err) {
            why = r == 0 ? "connect timeout" : "connect error " + std::to_string(err);
            close_fd(s);
            return -1;
        }
        set_blocking(s, true);
        return s;
    }

    void parse(std::vector<uint8_t> &b) {
        size_t i = 0;
        while (b.size() - i >= 13) {
            const uint8_t *p = &b[i];
            size_t n = p[1] | (size_t)(p[2] & 3) << 8;
            uint8_t c8 = 0x77;
            for (int k = 0; k < 3; ++k) c8 = kCrc8[p[k] ^ c8];
            if (p[0] != 0x55 || n < 13 || c8 != p[3]) { ++i; continue; }
            if (b.size() - i < n) break;
            uint16_t c = 0x3692;
            for (size_t k = 0; k < n - 2; ++k) c = (uint16_t)(c >> 8 ^ kCrc16[(c ^ p[k]) & 0xFF]);
            if (p[n - 2] != (uint8_t)c || p[n - 1] != (uint8_t)(c >> 8)) { ++i; continue; }
            if (p[4] == kGimbal && p[9] == 4 && p[10] == 5 && n >= 19) {
                std::lock_guard<std::mutex> g(m);
                pitch = (int16_t)(p[11] | p[12] << 8);
                yaw = (int16_t)(p[15] | p[16] << 8);
                attitude_at = Clock::now();
                have_attitude = true;
            }
            on_packet(ctx, p[4], p[9], p[10], (p[8] & 0x80) != 0, p[6] | p[7] << 8, p + 11, n - 13);
            i += n;
        }
        b.erase(b.begin(), b.begin() + (long)i);
    }

    void run() {
        while (!stop) {
            std::string why;
            int s = open_socket(why);
            if (s >= 0) {
                { std::lock_guard<std::mutex> g(m); fd = s; }
                on_status(ctx, OSMO_CTL_ONLINE, "");
                why = session(s);
                bool aborted;
                {
                    std::lock_guard<std::mutex> g(m);
                    aborted = moving;
                    moving = false;
                    speed(0, 0);
                    fd = -1;
                    have_attitude = false;
                }
                close_fd(s);
                if (aborted && !stop) on_move(ctx, move_id, OSMO_MOVE_ABORTED, "connection lost");
            }
            if (!stop) on_status(ctx, OSMO_CTL_OFFLINE, why.c_str());
            for (int i = 0; i < 10 && !stop; ++i) std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
    }

    std::string session(int s) {
        std::vector<uint8_t> buf;
        uint8_t tmp[8192];
        auto last_rx = Clock::now(), last_tick = Clock::now();
        while (!stop) {
            fd_set r;
            FD_ZERO(&r); FD_SET(s, &r);
            timeval tv{0, 10000};
            if (select(s + 1, &r, nullptr, nullptr, &tv) > 0) {
                int n = (int)recv(s, (char *)tmp, sizeof tmp, 0);
                if (n <= 0) return n == 0 ? "closed by the handle" : net_error();
                last_rx = Clock::now();
                buf.insert(buf.end(), tmp, tmp + n);
                if (std::search(tmp, tmp + n, (const uint8_t *)"illegal", (const uint8_t *)"illegal" + 7) != tmp + n)
                    return "refused by the handle (illegal connection)";
                parse(buf);
            }
            if (since(last_rx) > 5) return "no data from the handle";
            if (since(last_tick) >= 0.05) {
                last_tick = Clock::now();
                std::string why;
                int done, id;
                { std::lock_guard<std::mutex> g(m); done = gimbal_tick(why); id = move_id; }
                if (done >= 0) on_move(ctx, id, done, why.c_str());
            }
        }
        return "stopped";
    }
};

osmo_ctl *osmo_ctl_start(const char *ip, int port, osmo_ctl_status_cb s, osmo_ctl_packet_cb p,
                         osmo_ctl_move_cb mv, void *ctx) {
#ifdef _WIN32
    WSADATA w;
    WSAStartup(MAKEWORD(2, 2), &w);
#endif
    auto *c = new osmo_ctl;
    c->ip = ip;
    c->port = port;
    c->on_status = s;
    c->on_packet = p;
    c->on_move = mv;
    c->ctx = ctx;
    c->thread = std::thread([c] { c->run(); });
    return c;
}

void osmo_ctl_stop(osmo_ctl *c) {
    if (!c) return;
    c->stop = true;
    c->thread.join();
    delete c;
}

int osmo_ctl_send(osmo_ctl *c, int dst, int set, int cmd, const uint8_t *data, size_t len) {
    if (!c || len > 64 || !allowed(dst, set, cmd)) return -1;
    std::lock_guard<std::mutex> g(c->m);
    return c->transmit(dst, set, cmd, data, len, true);
}

void osmo_ctl_speed(osmo_ctl *c, int yaw, int pitch) {
    if (!c) return;
    std::lock_guard<std::mutex> g(c->m);
    if (c->moving) return;
    c->joy_yaw = yaw;
    c->joy_pitch = pitch;
    c->joy_at = Clock::now();
}

void osmo_ctl_center(osmo_ctl *c) {
    if (!c) return;
    std::lock_guard<std::mutex> g(c->m);
    if (c->moving) return;
    c->joy_yaw = c->joy_pitch = 0;
    const uint8_t d[10] = {0, 0, 0, 0, 0, 0, 0, 0, 1, 0};
    c->transmit(kGimbal, 4, 0x0A, d, sizeof d, false);
}

int osmo_ctl_follow(osmo_ctl *c, int profile, int speed, int deadband, int accel) {
    if (!c || profile > 4 || speed < 0 || speed > 100 || deadband < 0 || deadband > 90 || accel < 0 || accel > 30)
        return -1;
    std::vector<uint8_t> d;  // id, size, value
    if (profile >= 0) d = {0x00, 1, (uint8_t)profile};
    const int v[6][2] = {{0x02, speed}, {0x03, speed}, {0x04, deadband}, {0x05, deadband}, {0x0E, accel}, {0x0F, accel}};
    for (auto &p : v) d.insert(d.end(), {(uint8_t)p[0], 2, (uint8_t)p[1], 0});
    std::lock_guard<std::mutex> g(c->m);
    return c->transmit(kGimbal, 4, 0x0F, d.data(), d.size(), true);
}

int osmo_ctl_move(osmo_ctl *c, int yaw, int pitch, double seconds, int curve) {
    if (!c) return -1;
    std::lock_guard<std::mutex> g(c->m);
    if (c->fd < 0 || c->moving || !c->have_attitude || since(c->attitude_at) > kTelemetryMax) return -1;
    c->from_yaw = c->yaw;
    c->from_pitch = c->pitch;
    c->to_yaw = yaw;
    c->to_pitch = pitch;
    double dist = std::max(std::fabs(yaw - c->yaw), std::fabs(pitch - c->pitch));
    // Peak speed of the smooth curve is 1.875 x the average.
    double peak = curve == OSMO_CURVE_SMOOTH ? 1.875 : 1.0;
    c->duration = std::max(seconds, dist * peak / (seconds > 0 ? kMaxSpeed * 0.9 : 200.0));
    c->curve = curve;
    c->settle = 0;
    c->move_at = Clock::now();
    c->moving = true;
    return ++c->move_id;
}

void osmo_ctl_halt(osmo_ctl *c) {
    if (!c) return;
    int id = -1;
    {
        std::lock_guard<std::mutex> g(c->m);
        c->joy_yaw = c->joy_pitch = 0;
        if (c->moving) id = c->move_id;
        c->moving = false;
        c->speed(0, 0);
    }
    if (id >= 0) c->on_move(c->ctx, id, OSMO_MOVE_ABORTED, "stopped");
}
