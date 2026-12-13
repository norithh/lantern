// lantern: minimal zlib stream writer for kitty graphics o=z.
//
// one final deflate block with the fixed Huffman code and greedy LZ77 over a
// hash chain. far from zlib's ratio at level 9, but pixel data is mostly long
// runs and short-distance repeats and this gets most of that win. it exists so
// the build needs no zlib, and has no dependencies beyond libc.
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

#define WINDOW 32768u
#define HASH_BITS 15
#define MAX_MATCH 258
#define MIN_MATCH 3
#define MAX_CHAIN 24
#define NICE_MATCH 128

static const uint16_t len_base[29] = {3,  4,  5,  6,  7,  8,  9,  10, 11,  13,  15,  17,  19,  23, 27,
                                      31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258};
static const uint8_t len_extra[29] = {0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2,
                                      2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0};
static const uint16_t dist_base[30] = {1,   2,   3,   4,   5,   7,    9,    13,   17,   25,
                                       33,  49,  65,  97,  129, 193,  257,  385,  513,  769,
                                       1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577};
static const uint8_t dist_extra[30] = {0, 0, 0, 0, 1, 1, 2, 2,  3,  3,  4,  4,  5,  5,  6,
                                       6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13};

typedef struct {
    uint8_t *dst;
    size_t cap, len;
    uint64_t acc;
    int nbits;
    int overflow;
} Out;

static void put_bits(Out *o, uint32_t v, int n) {
    o->acc |= (uint64_t)v << o->nbits;
    o->nbits += n;
    while (o->nbits >= 8) {
        if (o->len < o->cap) o->dst[o->len] = (uint8_t)o->acc; else o->overflow = 1;
        o->len++;
        o->acc >>= 8;
        o->nbits -= 8;
    }
}

// huffman codes are packed most significant bit first
static void put_code(Out *o, uint32_t code, int n) {
    uint32_t r = 0;
    for (int i = 0; i < n; i++) r |= ((code >> i) & 1u) << (n - 1 - i);
    put_bits(o, r, n);
}

// fixed literal/length code, RFC 1951 3.2.6
static void put_litlen(Out *o, int sym) {
    if (sym < 144) put_code(o, 0x30u + (uint32_t)sym, 8);
    else if (sym < 256) put_code(o, 0x190u + (uint32_t)(sym - 144), 9);
    else if (sym < 280) put_code(o, (uint32_t)(sym - 256), 7);
    else put_code(o, 0xC0u + (uint32_t)(sym - 280), 8);
}

static void put_match(Out *o, int len, int dist) {
    int lc = 28;
    while (len < len_base[lc]) lc--;
    put_litlen(o, 257 + lc);
    if (len_extra[lc]) put_bits(o, (uint32_t)(len - len_base[lc]), len_extra[lc]);
    int dc = 29;
    while (dist < dist_base[dc]) dc--;
    put_code(o, (uint32_t)dc, 5);
    if (dist_extra[dc]) put_bits(o, (uint32_t)(dist - dist_base[dc]), dist_extra[dc]);
}

static uint32_t hash3(const uint8_t *p) {
    uint32_t v = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16);
    return (v * 2654435761u) >> (32 - HASH_BITS);
}

static uint32_t adler32(const uint8_t *p, size_t n) {
    uint32_t a = 1, b = 0;
    while (n) {
        size_t k = n < 5552 ? n : 5552;
        n -= k;
        while (k--) { a += *p++; b += a; }
        a %= 65521u;
        b %= 65521u;
    }
    return (b << 16) | a;
}

// worst case: every byte a 9-bit literal, plus header, end code and checksum
size_t lantern_zlib_bound(size_t n) { return n + n / 8 + 32; }

// compress src[0..n] to a zlib stream in dst[0..cap]. returns the stream
// length, or 0 if it doesn't fit in cap (or on allocation failure).
size_t lantern_zlib_compress(const uint8_t *src, size_t n, uint8_t *dst, size_t cap) {
    if (n > 0xFFFFFFF0u) return 0;
    // positions are stored +1 so 0 means empty
    uint32_t *head = calloc((size_t)1 << HASH_BITS, sizeof(uint32_t));
    uint32_t *prev = calloc(WINDOW, sizeof(uint32_t));
    if (!head || !prev) { free(head); free(prev); return 0; }

    Out o = {dst, cap, 0, 0, 0, 0};
    put_bits(&o, 0x78u | (0x01u << 8), 16); // zlib header, 32K window, fastest
    put_bits(&o, 1, 1); // final block
    put_bits(&o, 1, 2); // fixed huffman

    size_t i = 0;
    while (i < n) {
        int best_len = 0;
        size_t best_dist = 0;
        if (i + MIN_MATCH <= n) {
            uint32_t h = hash3(src + i);
            uint32_t cand = head[h];
            int chain = MAX_CHAIN;
            size_t max_len = n - i < MAX_MATCH ? n - i : MAX_MATCH;
            while (cand && chain--) {
                size_t pos = cand - 1;
                size_t dist = i - pos;
                if (dist > WINDOW) break;
                if (src[pos + (size_t)best_len] == src[i + (size_t)best_len] || best_len == 0) {
                    size_t l = 0;
                    while (l < max_len && src[pos + l] == src[i + l]) l++;
                    if (l >= MIN_MATCH && (int)l > best_len) {
                        best_len = (int)l;
                        best_dist = dist;
                        if (l >= NICE_MATCH || l == max_len) break;
                    }
                }
                uint32_t next = prev[pos % WINDOW];
                if (next && next - 1 >= pos) break; // stale slot, chain is over
                cand = next;
            }
        }

        size_t step = 1;
        if (best_len >= MIN_MATCH) {
            put_match(&o, best_len, (int)best_dist);
            step = (size_t)best_len;
        } else {
            put_litlen(&o, src[i]);
        }
        // index every position the step covers so later matches can find it
        for (size_t k = 0; k < step; k++) {
            size_t p = i + k;
            if (p + MIN_MATCH > n) break;
            uint32_t h = hash3(src + p);
            prev[p % WINDOW] = head[h];
            head[h] = (uint32_t)(p + 1);
        }
        i += step;
        if (o.overflow) break;
    }
    put_litlen(&o, 256);
    if (o.nbits > 0) put_bits(&o, 0, 8 - o.nbits);
    uint32_t ad = adler32(src, n);
    uint8_t tail[4] = {(uint8_t)(ad >> 24), (uint8_t)(ad >> 16), (uint8_t)(ad >> 8), (uint8_t)ad};
    for (int k = 0; k < 4; k++) put_bits(&o, tail[k], 8);

    free(head);
    free(prev);
    return o.overflow ? 0 : o.len;
}
