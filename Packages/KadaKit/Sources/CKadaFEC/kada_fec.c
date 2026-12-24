#include "kada_fec.h"
#include <pthread.h>
#include <string.h>
#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

#define MAX_K 128
#define MAX_M 64

static uint8_t gf_exp[512];
static uint8_t gf_log[256];
static pthread_once_t once = PTHREAD_ONCE_INIT;

static void build_tables(void) {
    int x = 1;
    for (int i = 0; i < 255; i++) {
        gf_exp[i] = (uint8_t)x;
        gf_log[x] = (uint8_t)i;
        x <<= 1;
        if (x & 0x100) x ^= 0x11d;
    }
    for (int i = 255; i < 512; i++) gf_exp[i] = gf_exp[i - 255];
}

static inline uint8_t gf_mul(uint8_t a, uint8_t b) {
    return (a && b) ? gf_exp[gf_log[a] + gf_log[b]] : 0;
}

static inline uint8_t gf_inv(uint8_t a) { return gf_exp[255 - gf_log[a]]; }

// Row i, column j. x = 255 - i and y = j never collide: i < 64, j < 128.
static inline uint8_t coef(int i, int j) { return gf_inv((uint8_t)((255 - i) ^ j)); }

// dst ^= c * src
static void mul_add(uint8_t *dst, const uint8_t *src, uint8_t c, size_t len) {
    if (c == 0) return;
    uint8_t lo[16], hi[16];
    for (int i = 0; i < 16; i++) {
        lo[i] = gf_mul(c, (uint8_t)i);
        hi[i] = gf_mul(c, (uint8_t)(i << 4));
    }
    size_t n = 0;
#if defined(__ARM_NEON)
    const uint8x16_t tl = vld1q_u8(lo), th = vld1q_u8(hi), mask = vdupq_n_u8(0x0f);
    for (; n + 16 <= len; n += 16) {
        uint8x16_t s = vld1q_u8(src + n);
        uint8x16_t p = veorq_u8(vqtbl1q_u8(tl, vandq_u8(s, mask)), vqtbl1q_u8(th, vshrq_n_u8(s, 4)));
        vst1q_u8(dst + n, veorq_u8(vld1q_u8(dst + n), p));
    }
#endif
    for (; n < len; n++) dst[n] ^= lo[src[n] & 15] ^ hi[src[n] >> 4];
}

void kada_fec_encode(const uint8_t *data, int k, uint8_t *parity, int m, size_t len) {
    pthread_once(&once, build_tables);
    memset(parity, 0, (size_t)m * len);
    for (int i = 0; i < m; i++)
        for (int j = 0; j < k; j++)
            mul_add(parity + (size_t)i * len, data + (size_t)j * len, coef(i, j), len);
}

int kada_fec_decode(uint8_t *data, int k, uint8_t *parity, int m, size_t len, const uint8_t *have) {
    pthread_once(&once, build_tables);
    if (k > MAX_K || m > MAX_M) return -1;
    int missing[MAX_M], rows[MAX_M], e = 0, r = 0;
    for (int j = 0; j < k; j++) {
        if (have[j]) continue;
        if (e == MAX_M) return -1;
        missing[e++] = j;
    }
    if (e == 0) return 0;
    for (int i = 0; i < m && r < e; i++)
        if (have[k + i]) rows[r++] = i;
    if (r < e) return -1;

    // Parity minus the known data leaves e equations in the e missing shards.
    static _Thread_local uint8_t a[MAX_M][2 * MAX_M];
    for (int x = 0; x < e; x++) {
        uint8_t *p = parity + (size_t)rows[x] * len;
        for (int j = 0; j < k; j++)
            if (have[j]) mul_add(p, data + (size_t)j * len, coef(rows[x], j), len);
        memset(a[x], 0, (size_t)(2 * e));
        for (int y = 0; y < e; y++) a[x][y] = coef(rows[x], missing[y]);
        a[x][e + x] = 1;
    }
    // Invert by Gauss–Jordan. Cauchy submatrices are never singular.
    for (int c = 0; c < e; c++) {
        int piv = c;
        while (piv < e && a[piv][c] == 0) piv++;
        if (piv == e) return -1;
        if (piv != c)
            for (int y = 0; y < 2 * e; y++) { uint8_t t = a[c][y]; a[c][y] = a[piv][y]; a[piv][y] = t; }
        uint8_t inv = gf_inv(a[c][c]);
        for (int y = 0; y < 2 * e; y++) a[c][y] = gf_mul(a[c][y], inv);
        for (int x = 0; x < e; x++) {
            uint8_t f = a[x][c];
            if (x == c || f == 0) continue;
            for (int y = 0; y < 2 * e; y++) a[x][y] ^= gf_mul(f, a[c][y]);
        }
    }
    for (int y = 0; y < e; y++) {
        uint8_t *out = data + (size_t)missing[y] * len;
        memset(out, 0, len);
        for (int x = 0; x < e; x++) mul_add(out, parity + (size_t)rows[x] * len, a[y][e + x], len);
    }
    return 0;
}
