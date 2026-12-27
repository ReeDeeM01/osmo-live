// Fake camera for tests: loops an H.264 file over UDT in real time.
// usage: fake_camera <port> <file.h264> <file duration, seconds> [drop client after N seconds, once]
#include "udt.h"
#include <chrono>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <thread>
#include <vector>
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#endif

int main(int argc, char **argv) {
    if (argc < 4) return 64;
    std::vector<char> data;
    FILE *f = fopen(argv[2], "rb");
    if (!f) return 1;
    char b[4096];
    for (size_t n; (n = fread(b, 1, sizeof b, f)) > 0;) data.insert(data.end(), b, b + n);
    fclose(f);
    UDT::startup();
    UDTSOCKET s = UDT::socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in a;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_port = htons((unsigned short)atoi(argv[1]));
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (UDT::ERROR == UDT::bind(s, (sockaddr *)&a, sizeof a)) return 2;
    UDT::listen(s, 4);
    printf("ready\n");
    fflush(stdout);
    const double rate = data.size() / atof(argv[3]);
    double drop = argc > 4 ? atof(argv[4]) : 0;
    while (true) {
        sockaddr_in p;
        int l = sizeof p;
        UDTSOCKET k = UDT::accept(s, (sockaddr *)&p, &l);
        if (k == UDT::INVALID_SOCK) return 3;
        printf("client\n");
        fflush(stdout);
        const double limit = drop;
        drop = 0;
        std::thread([k, &data, rate, limit] {
            auto t0 = std::chrono::steady_clock::now();
            for (size_t sent = 0;;) {
                double t = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
                if (limit > 0 && t > limit) break;
                while (sent < (size_t)(t * rate)) {
                    size_t off = sent % data.size();
                    int n = (int)std::min<size_t>(1400, data.size() - off);
                    int r = UDT::send(k, data.data() + off, n, 0);
                    if (r <= 0) { UDT::close(k); return; }
                    sent += (size_t)r;
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(5));
            }
            UDT::close(k);
        }).detach();
    }
}
