// 32-bit programs for the test of the processor of 32-bit games. Built by guest32.sh into guest32.inc.
typedef unsigned char u8; typedef unsigned u32; typedef unsigned long long u64; typedef int s32;
#include <arm_neon.h>
#define P __attribute__((noinline))
extern "C" void* memset(void* d, int c, u32 n) { u8* p = (u8*)d; while (n--) { *p++ = (u8)c; asm volatile("" ::: "memory"); } return d; }
extern "C" void* memcpy(void* d, const void* s, u32 n) { u8* p = (u8*)d; const u8* q = (const u8*)s; while (n--) { *p++ = *q++; asm volatile("" ::: "memory"); } return d; }
extern "C" void* memmove(void* d, const void* s, u32 n) { return memcpy(d, s, n); }
extern "C" void __aeabi_memclr4(void* d, u32 n) { memset(d, 0, n); }
extern "C" void __aeabi_memcpy4(void* d, const void* s, u32 n) { memcpy(d, s, n); }

extern "C" P u32 Integers(u8*, u32 n) { u32 a = n, b = 7; for (u32 k = 0; k < n * 1000; k++) { a = a * 1664525u + b; b ^= a >> 13; if (a & 64) b += k; if ((a & 7) == 3) b -= a; } return a ^ b; }
extern "C" P u32 Memory(u8* m, u32 n) { u32* v = (u32*)m; for (u32 k = 0; k < 65536; k++) v[k] = k * 2654435761u; u32 s = 0; for (u32 r = 0; r < n; r++) for (u32 k = 1; k < 65536; k++) { v[k] += v[k - 1] >> 3; s += v[(v[k] >> 7) & 65535]; } return s; }
struct Node { u32 next, other; float x, y, z; u32 id; };
extern "C" P u32 Pointers(u8* m, u32 n) { Node* v = (Node*)m; const u32 c = 4096; for (u32 k = 0; k < c; k++) v[k] = {(k * 1103u + 7) % c, (k * 31u + 5) % c, (float)k, 1, 2, k}; Node* p = v; u32 s = 0; for (u32 k = 0; k < n * 1000; k++) { p->x += p->y * 0.5f; s += p->id; p = v + ((p->id & 1) ? p->next : p->other); if (p->x > 1e6f) p->x = 0; if (p == v + p->next) p = &v[k % c]; } return s; }
extern "C" P u32 Vectors(u8* m, u32 n) { float* v = (float*)m; for (u32 k = 0; k < 4096; k++) v[k] = (float)k * 0.0002f; for (u32 r = 0; r < n; r++) for (u32 k = 0; k < 4096 - 16; k += 4) vst1q_f32(v + k, vmlaq_n_f32(vmulq_n_f32(vld1q_f32(v + k), 0.99f), vmulq_f32(vld1q_f32(v + k + 4), vld1q_f32(v + k + 8)), 1e-2f)); float s = 0; for (u32 k = 0; k < 4096; k++) s += __builtin_sqrtf(__builtin_fabsf(v[k])); u32 out; __builtin_memcpy(&out, &s, 4); return out; }
// what a game does all day: move bodies about, matrix by vector, distances, branches on the results
struct Body { float px, py, pz, vx, vy, vz, qx, qy, qz, qw, r; u32 hits; };
P static float Dot(const float* a, const float* b) { return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; }
extern "C" P u32 Physics(u8* m, u32 n) {
    Body* b = (Body*)m; const u32 c = 64;
    for (u32 k = 0; k < c; k++) b[k] = {(float)(k % 8), (float)(k / 8), (float)(k % 5), (float)(k % 3) - 1, (float)(k % 7) - 3, 0.5f, 0, 0, 0, 1, 0.4f + (float)(k % 4) * 0.1f, 0};
    for (u32 r = 0; r < n; r++) for (u32 k = 0; k < c; k++) {
        Body& a = b[k]; const float dt = 1.f / 60; a.vy -= 9.8f * dt; a.px += a.vx * dt; a.py += a.vy * dt; a.pz += a.vz * dt;
        if (a.py < a.r) { a.py = a.r; a.vy = -a.vy * 0.8f; a.hits++; } if (a.px < 0 || a.px > 8) a.vx = -a.vx; if (a.pz < 0 || a.pz > 8) a.vz = -a.vz;
        const float w = 0.01f * a.vx; a.qx += w * a.qw; a.qw -= w * a.qx; const float l = __builtin_sqrtf(a.qx * a.qx + a.qy * a.qy + a.qz * a.qz + a.qw * a.qw); a.qx /= l; a.qw /= l;
        for (u32 j = k + 1; j < k + 5 && j < c; j++) { Body& o = b[j]; const float d[3]{o.px - a.px, o.py - a.py, o.pz - a.pz}; const float q = Dot(d, d), s = a.r + o.r; if (q < s * s && q > 0.0001f) { const float i = 1 / __builtin_sqrtf(q); a.vx -= d[0] * i * 0.1f; o.vx += d[0] * i * 0.1f; o.hits++; } }
    }
    u32 h = 0; for (u32 k = 0; k < c * sizeof(Body) / 4; k++) h = h * 31 + ((u32*)m)[k]; return h;
}
struct Shape { u32 w; virtual u32 Area(u32) const = 0; };
struct Square : Shape { P u32 Area(u32 k) const override { return w * w + k; } };
struct Line : Shape { P u32 Area(u32 k) const override { return w ^ k; } };
struct Other : Shape { P u32 Area(u32 k) const override { return w - (k >> 3); } };
inline void* operator new(u32, void* p) { return p; }
extern "C" P u32 Virtual(u8* m, u32 n) { Shape** v = (Shape**)m; u8* p = m + 65536; for (u32 k = 0; k < 256; k++, p += 32) { v[k] = k * 7 % 3 == 0 ? (Shape*)new (p) Square : k % 3 == 1 ? (Shape*)new (p) Line : (Shape*)new (p) Other; v[k]->w = k; } u32 s = 0; for (u32 r = 0; r < n * 4; r++) for (u32 k = 0; k < 256; k++) s += v[k]->Area(s); return s; }
extern "C" P u32 Fib(u32 n) { return n < 2 ? n : Fib(n - 1) + Fib(n - 2); }
extern "C" P u32 Recursion(u8*, u32 n) { return Fib(n); }
extern "C" P u32 Locks(u8* m, u32 n) { u32* v = (u32*)m; *v = 0; for (u32 k = 0; k < n * 100; k++) { u32 a, b; asm volatile("1: ldrex %0, %2\n add %0, %0, #3\n strex %1, %0, %2\n cmp %1, #0\n bne 1b" : "=&r"(a), "=&r"(b), "+Q"(*v) :: "cc"); } return *v; }
P static void Sort(u32* v, s32 a, s32 b) { while (a < b) { s32 i = a, j = b; const u32 p = v[(a + b) / 2]; while (i <= j) { while (v[i] < p) i++; while (v[j] > p) j--; if (i <= j) { const u32 t = v[i]; v[i] = v[j]; v[j] = t; i++; j--; } } if (j - a < b - i) { Sort(v, a, j); a = i; } else { Sort(v, i, b); b = j; } } }
extern "C" P u32 Sorting(u8* m, u32 n) { u32* v = (u32*)m; u32 x = 2463534242u; for (u32 k = 0; k < n * 100; k++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; v[k] = x; } Sort(v, 0, (s32)(n * 100) - 1); u32 s = 0; for (u32 k = 0; k < n * 100; k++) s = s * 31 + v[k]; return s; }
extern "C" P u32 Script(u8* m, u32 n) { // an interpreter: a jump table and little work for each step
    u8* c = m; for (u32 k = 0; k < 1024; k++) c[k] = (u8)((k * 73 + (k >> 3)) % 11); u32 a = 1, b = 2, pc = 0; *(u32*)(m + 2048) = 0;
    for (u32 k = 0; k < n * 1000; k++) { switch (c[pc++ & 1023]) { case 0: a += b; break; case 1: b ^= a; break; case 2: a = a << 3 | a >> 29; break; case 3: if (a & 1) pc += 3; break; case 4: b -= 7; break; case 5: a *= 5; break; case 6: *(u32*)(m + 2048) = a; break; case 7: b += *(u32*)(m + 2048); break; case 8: a -= b >> 2; break; case 9: b = __builtin_clz(b | 1) + b; break; default: a++; } } return a ^ b; }
extern "C" __attribute__((section(".first"), used)) u32 (*const table[])(u8*, u32) = {Integers, Memory, Pointers, Vectors, Physics, Virtual, Recursion, Locks, Sorting, Script};
#ifdef PRINT // under qemu-arm: what the results have to be
static u32 numbers[] = {
#include "guest32_sizes.inc"
};
static u8 space[1 << 20] __attribute__((aligned(4096)));
extern "C" void _start() {
    for (u32 k = 0; k < sizeof(table) / 4; k++) { u32 v = table[k](space, numbers[k]); char t[12]; for (int i = 0; i < 8; i++) t[i + 2] = "0123456789abcdef"[v >> (28 - i * 4) & 15]; t[0] = '0'; t[1] = 'x'; t[10] = ','; t[11] = '\n'; register u32 r0 asm("r0") = 1; register char* r1 asm("r1") = t; register u32 r2 asm("r2") = 12; register u32 r7 asm("r7") = 4; asm volatile("svc 0" : "+r"(r0) : "r"(r1), "r"(r2), "r"(r7) : "memory"); }
    register u32 r0 asm("r0") = 0; register u32 r7 asm("r7") = 1; asm volatile("svc 0" :: "r"(r0), "r"(r7)); for (;;) {}
}
#endif
