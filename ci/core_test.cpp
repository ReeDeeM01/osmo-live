// usage: core_test <ip> <port> <seconds> [out.h264]; exit 0 when video was live
#include "osmo_core.h"
#include <atomic>
#include <chrono>
#include <stdio.h>
#include <stdlib.h>
#include <thread>
static std::atomic<int> frames{0}, keys{0};
static FILE *out;
static void put(const uint8_t *p, size_t n) { fwrite("\0\0\0\1", 1, 4, out); fwrite(p, 1, n, out); }
int main(int c, char **v) {
    if (c < 4) return 64;
    out = c > 4 ? fopen(v[4], "wb") : nullptr;
    auto *o = osmo_start(v[1], atoi(v[2]),
        [](void *, int s, const char *d) { printf("state %d %s\n", s, d); fflush(stdout); },
        [](void *, const uint8_t *a, size_t n, const uint8_t *sps, size_t sn, const uint8_t *pps, size_t pn, int key) {
            ++frames; keys += key;
            if (!out) return;
            if (key) { put(sps, sn); put(pps, pn); }
            for (size_t i = 0; i + 4 <= n;) {
                size_t l = (size_t)a[i] << 24 | a[i + 1] << 16 | a[i + 2] << 8 | a[i + 3];
                put(a + i + 4, l); i += 4 + l;
            }
        }, nullptr);
    std::this_thread::sleep_for(std::chrono::milliseconds((int)(atof(v[3]) * 1000)));
    osmo_stop(o);
    if (out) fclose(out);
    printf("frames %d keys %d\n", (int)frames, (int)keys);
    return frames > 0 && keys > 0 ? 0 : 1;
}
