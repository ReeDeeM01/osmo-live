#pragma once
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <sys/socket.h>
#endif

// Finds this device's address in the camera's /24, so sockets are bound to
// Wi-Fi even when cellular or a VPN owns the default route.
inline bool osmo_local_address(in_addr peer, in_addr *out) {
#ifdef _WIN32
    (void)peer;
    out->s_addr = htonl(INADDR_ANY);  // the Windows build is only used for tests
    return true;
#else
    ifaddrs *list = nullptr;
    if (getifaddrs(&list) != 0) return false;
    bool found = false;
    const uint32_t mask = htonl(0xFFFFFF00u);
    for (ifaddrs *i = list; i && !found; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
        in_addr a = ((sockaddr_in *)i->ifa_addr)->sin_addr;
        if ((a.s_addr & mask) == (peer.s_addr & mask)) {
            *out = a;
            found = true;
        }
    }
    freeifaddrs(list);
    return found;
#endif
}
