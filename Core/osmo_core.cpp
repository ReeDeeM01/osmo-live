#include "osmo_core.h"
#include "udt.h"

#include <atomic>
#include <chrono>
#include <mutex>
#include <string.h>
#include <string>
#include <thread>
#include <vector>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <sys/socket.h>
#endif

using Clock = std::chrono::steady_clock;
using Bytes = std::vector<uint8_t>;

namespace {

double seconds_since(Clock::time_point t) {
    return std::chrono::duration<double>(Clock::now() - t).count();
}

// first_mb_in_slice is ue(v); value 0 is coded as a single 1 bit.
bool starts_picture(const uint8_t *nal, size_t len) { return len > 1 && (nal[1] & 0x80); }

// Splits an Annex-B byte stream into access units.
class AccessUnits {
public:
    template <class Emit> void feed(const uint8_t *data, size_t len, Emit emit) {
        buf_.insert(buf_.end(), data, data + len);
        size_t i = scan_;
        while (i + 3 <= buf_.size()) {
            if (buf_[i] == 0 && buf_[i + 1] == 0 && buf_[i + 2] == 1) {
                if (start_ != kNone) {
                    size_t end = i;
                    while (end > start_ && buf_[end - 1] == 0) --end;
                    if (end > start_) nal(&buf_[start_], end - start_, emit);
                }
                start_ = i + 3;
                i += 3;
            } else {
                ++i;
            }
        }
        size_t drop = start_ == kNone ? i : start_;
        buf_.erase(buf_.begin(), buf_.begin() + (long)drop);
        if (start_ != kNone) start_ = 0;
        scan_ = i - drop;
        if (buf_.size() > 4 * 1024 * 1024) {  // garbage guard
            buf_.clear();
            start_ = kNone;
            scan_ = 0;
        }
    }

private:
    static constexpr size_t kNone = (size_t)-1;

    template <class Emit> void nal(const uint8_t *p, size_t len, Emit &emit) {
        int type = p[0] & 0x1F;
        bool slice = type == 1 || type == 5;
        bool boundary = (type >= 6 && type <= 9) || (slice && starts_picture(p, len));
        if (boundary && !au_.empty()) {
            if (synced_) emit(au_, sps_, pps_, key_);
            au_.clear();
            key_ = false;
        }
        if (type == 7) sps_.assign(p, p + len);
        if (type == 8) pps_.assign(p, p + len);
        if (!slice) return;
        if (type == 5 && !sps_.empty() && !pps_.empty()) synced_ = true;
        if (!synced_) return;
        if (type == 5) key_ = true;
        uint32_t n = (uint32_t)len;
        const uint8_t head[4] = {(uint8_t)(n >> 24), (uint8_t)(n >> 16), (uint8_t)(n >> 8), (uint8_t)n};
        au_.insert(au_.end(), head, head + 4);
        au_.insert(au_.end(), p, p + len);
    }

    Bytes buf_, au_, sps_, pps_;
    size_t start_ = kNone, scan_ = 0;
    bool synced_ = false, key_ = false;
};

// Finds this device's address in the camera's /24, so the socket is bound to
// Wi-Fi even when cellular or a VPN owns the default route.
bool local_address(in_addr camera, in_addr *out) {
#ifdef _WIN32
    (void)camera;
    out->s_addr = htonl(INADDR_ANY);  // Windows build is only used for tests
    return true;
#else
    ifaddrs *list = nullptr;
    if (getifaddrs(&list) != 0) return false;
    bool found = false;
    const uint32_t mask = htonl(0xFFFFFF00u);
    for (ifaddrs *i = list; i && !found; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
        in_addr a = ((sockaddr_in *)i->ifa_addr)->sin_addr;
        if ((a.s_addr & mask) == (camera.s_addr & mask)) {
            *out = a;
            found = true;
        }
    }
    freeifaddrs(list);
    return found;
#endif
}

}  // namespace

struct osmo_client {
    std::string ip;
    int port;
    osmo_status_cb on_status;
    osmo_frame_cb on_frame;
    void *ctx;
    std::atomic<bool> stop{false};
    std::thread thread;

    void status(int state, const std::string &detail = "") {
        if (!stop) on_status(ctx, state, detail.c_str());
    }

    void run() {
        while (!stop) {
            session();
            for (int i = 0; i < 10 && !stop; ++i)
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
    }

    void session() {
        sockaddr_in remote{}, local{};
        remote.sin_family = local.sin_family = AF_INET;
        remote.sin_port = htons((uint16_t)port);
        if (inet_pton(AF_INET, ip.c_str(), &remote.sin_addr) != 1) {
            status(OSMO_LOST, "bad camera address " + ip);
            return;
        }
        if (!local_address(remote.sin_addr, &local.sin_addr)) {
            status(OSMO_NO_WIFI);
            return;
        }
        status(OSMO_CONNECTING);
        UDTSOCKET s = UDT::socket(AF_INET, SOCK_STREAM, 0);
        if (s == UDT::INVALID_SOCK) {
            status(OSMO_LOST, std::string("socket: ") + UDT::getlasterror().getErrorMessage());
            return;
        }
        std::string error = stream(s, remote, local);
        UDT::close(s);
        status(OSMO_LOST, error);
    }

    std::string stream(UDTSOCKET s, sockaddr_in &remote, sockaddr_in &local) {
        int rcvbuf = 4 * 1024 * 1024, timeout_ms = 500;
        UDT::setsockopt(s, 0, UDT_RCVBUF, &rcvbuf, sizeof rcvbuf);
        UDT::setsockopt(s, 0, UDT_RCVTIMEO, &timeout_ms, sizeof timeout_ms);
        if (UDT::ERROR == UDT::bind(s, (sockaddr *)&local, sizeof local))
            return std::string("bind: ") + UDT::getlasterror().getErrorMessage();
        if (UDT::ERROR == UDT::connect(s, (sockaddr *)&remote, sizeof remote))
            return std::string("connect: ") + UDT::getlasterror().getErrorMessage();
        status(OSMO_WAITING_KEY);

        AccessUnits units;
        Bytes buf(65536);
        bool live = false;
        auto last = Clock::now();
        while (!stop) {
            int n = UDT::recv(s, (char *)buf.data(), (int)buf.size(), 0);
            if (n > 0) {
                units.feed(buf.data(), (size_t)n,
                           [&](const Bytes &au, const Bytes &sps, const Bytes &pps, bool key) {
                               if (stop) return;
                               if (!live) status(OSMO_LIVE);
                               live = true;
                               last = Clock::now();
                               on_frame(ctx, au.data(), au.size(), sps.data(), sps.size(),
                                        pps.data(), pps.size(), key);
                           });
            } else if (UDT::getlasterror().getErrorCode() != UDT::ERRORINFO::ETIMEOUT) {
                return std::string("recv: ") + UDT::getlasterror().getErrorMessage();
            }
            // The first key frame can take ~2.6 s, so allow more before it.
            if (seconds_since(last) > (live ? 4.0 : 8.0)) return "no video received";
        }
        return "stopped";
    }
};

osmo_client *osmo_start(const char *ip, int port, osmo_status_cb on_status,
                        osmo_frame_cb on_frame, void *ctx) {
    static std::once_flag once;
    std::call_once(once, [] { UDT::startup(); });
    auto *c = new osmo_client;
    c->ip = ip;
    c->port = port;
    c->on_status = on_status;
    c->on_frame = on_frame;
    c->ctx = ctx;
    c->thread = std::thread([c] { c->run(); });
    return c;
}

void osmo_stop(osmo_client *c) {
    if (!c) return;
    c->stop = true;
    c->thread.join();
    delete c;
}
