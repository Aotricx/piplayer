/*
 * piplayer-orb: fullscreen audio-reactive nebula orb for Raspberry Pi 5.
 * SDL2 (KMSDRM) + OpenGL ES 2.  Single file, no dependencies besides
 * SDL2, SDL2_ttf, SDL2_image and libm.
 *
 * Design rules: never block the render loop, never trust input files,
 * keep every buffer bounded, exit non-zero only when no display exists.
 */
#define _GNU_SOURCE
#include <SDL.h>
#include <SDL_image.h>
#include <SDL_ttf.h>
#include <SDL_opengles2.h>

#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <math.h>
#include <net/if.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef PI_F
#define PI_F 3.14159265f
#endif

/* ------------------------------------------------------------------ */
/* options / globals                                                  */
/* ------------------------------------------------------------------ */
typedef struct {
    int windowed, ww, wh;
    const char *snapshot;
    int frames;
    int fake_audio;
    float fake_level;
    int fake_song;         /* scripted 120 BPM music-like envelope instead of a flat level */
    const char *record;    /* directory for deterministic numbered PNG frames */
    int fps;               /* record frame rate */
    float seconds;         /* record length (after warm-up) */
    int no_audio;
    int overlay;           /* Wayland overlay under the browser session: any input closes it */
    const char *np_dir;
    float fixed_scale; /* >0 disables adaptation */
} opts_t;

static opts_t O;
static volatile sig_atomic_t g_quit = 0;
static void on_signal(int s) { (void)s; g_quit = 1; }

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}
static float clampf(float x, float a, float b) { return x < a ? a : (x > b ? b : x); }
static float lerpf(float a, float b, float t) { return a + (b - a) * t; }

/* tiny xorshift RNG (deterministic in snapshot mode) */
static uint32_t rng_state = 0x2545F491u;
static uint32_t rnd32(void) {
    uint32_t x = rng_state;
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    return rng_state = x;
}
static float rndf(void) { return (rnd32() >> 8) * (1.0f / 16777216.0f); }

/* ------------------------------------------------------------------ */
/* FFT + audio analysis                                               */
/* ------------------------------------------------------------------ */
#define FFT_N 1024
static float fft_cos[FFT_N / 2], fft_sin[FFT_N / 2], fft_win[FFT_N];
static uint16_t fft_rev[FFT_N];

static void fft_init(void) {
    for (int i = 0; i < FFT_N / 2; i++) {
        fft_cos[i] = cosf(2 * PI_F * i / FFT_N);
        fft_sin[i] = -sinf(2 * PI_F * i / FFT_N);
    }
    for (int i = 0; i < FFT_N; i++) {
        fft_win[i] = 0.5f - 0.5f * cosf(2 * PI_F * i / (FFT_N - 1));
        int r = 0, x = i;
        for (int b = 0; b < 10; b++) { r = (r << 1) | (x & 1); x >>= 1; }
        fft_rev[i] = (uint16_t)r;
    }
}

static void fft(float *re, float *im) {
    for (int i = 0; i < FFT_N; i++) {
        int j = fft_rev[i];
        if (j > i) {
            float t = re[i]; re[i] = re[j]; re[j] = t;
            t = im[i]; im[i] = im[j]; im[j] = t;
        }
    }
    for (int len = 2; len <= FFT_N; len <<= 1) {
        int half = len >> 1, step = FFT_N / len;
        for (int i = 0; i < FFT_N; i += len) {
            for (int k = 0; k < half; k++) {
                float wr = fft_cos[k * step], wi = fft_sin[k * step];
                int a = i + k, b = a + half;
                float tr = re[b] * wr - im[b] * wi;
                float ti = re[b] * wi + im[b] * wr;
                re[b] = re[a] - tr; im[b] = im[a] - ti;
                re[a] += tr; im[a] += ti;
            }
        }
    }
}

typedef struct {
    pid_t pid;
    int fd;
    double next_try;
    unsigned char carry[4];
    int ncarry;
    float ring[FFT_N * 2];
    unsigned widx;  /* free-running sample counter (wraps harmlessly) */
    double last_data;
    int have_audio; /* data received recently */
    /* analysis state */
    float peak[3];
    float env[4];   /* bass mid high energy (smoothed, 0..1) */
    float norm[3];
} audio_t;

static audio_t A = { .pid = -1, .fd = -1 };

static void audio_stop(audio_t *a) {
    if (a->fd >= 0) { close(a->fd); a->fd = -1; }
    if (a->pid > 0) {
        kill(a->pid, SIGTERM);
        int st;
        for (int i = 0; i < 20; i++) {
            if (waitpid(a->pid, &st, WNOHANG) != 0) { a->pid = -1; break; }
            usleep(10000);
        }
        if (a->pid > 0) { kill(a->pid, SIGKILL); waitpid(a->pid, &st, 0); a->pid = -1; }
    }
}

static void audio_start(audio_t *a, double now) {
    a->next_try = now + 3.0;
    int p[2];
    if (pipe2(p, O_CLOEXEC) < 0) return;
    pid_t pid = fork();
    if (pid < 0) { close(p[0]); close(p[1]); return; }
    if (pid == 0) {
        prctl(PR_SET_PDEATHSIG, SIGTERM);
        signal(SIGTERM, SIG_DFL);
        signal(SIGINT, SIG_DFL);
        sigset_t ss; sigemptyset(&ss); sigprocmask(SIG_SETMASK, &ss, NULL);
        dup2(p[1], 1);
        int dn = open("/dev/null", O_RDWR);
        if (dn >= 0) { dup2(dn, 0); dup2(dn, 2); }
        execlp("parec", "parec", "--device=@DEFAULT_MONITOR@", "--format=float32le",
               "--rate=48000", "--channels=1", "--raw", "--latency-msec=20", (char *)NULL);
        _exit(127);
    }
    close(p[1]);
    fcntl(p[0], F_SETFL, fcntl(p[0], F_GETFL) | O_NONBLOCK);
    a->fd = p[0]; a->pid = pid; a->ncarry = 0; a->last_data = now;
}

/* pull all pending bytes, never blocks */
static int audio_pump(audio_t *a, double now) {
    if (a->fd < 0) {
        if (now >= a->next_try) audio_start(a, now);
        return 0;
    }
    unsigned char buf[8192];
    int got = 0;
    for (int iter = 0; iter < 16; iter++) {
        ssize_t n = read(a->fd, buf, sizeof buf);
        if (n > 0) {
            got = 1;
            size_t off = 0;
            /* handle a carried partial float */
            while (a->ncarry && a->ncarry < 4 && off < (size_t)n) a->carry[a->ncarry++] = buf[off++];
            if (a->ncarry == 4) {
                float f; memcpy(&f, a->carry, 4); a->ncarry = 0;
                a->ring[a->widx++ & (FFT_N * 2 - 1)] = isfinite(f) ? f : 0.f;
            }
            size_t whole = (n - off) / 4;
            for (size_t i = 0; i < whole; i++) {
                float f; memcpy(&f, buf + off + i * 4, 4);
                a->ring[a->widx++ & (FFT_N * 2 - 1)] = (isfinite(f) && fabsf(f) < 16.f) ? f : 0.f;
            }
            off += whole * 4;
            while (off < (size_t)n) a->carry[a->ncarry++] = buf[off++];
            if (n < (ssize_t)sizeof buf) break;
        } else if (n == 0) { /* EOF: parec died */
            audio_stop(a); a->next_try = now + 3.0; return got;
        } else {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            if (errno == EINTR) continue;
            audio_stop(a); a->next_try = now + 3.0; return got;
        }
    }
    if (got) a->last_data = now;
    /* reap if it exited without EOF yet */
    if (a->pid > 0) {
        int st;
        if (waitpid(a->pid, &st, WNOHANG) > 0) { a->pid = -1; close(a->fd); a->fd = -1; a->next_try = now + 3.0; }
    }
    /* stalled (should not happen on a monitor source): restart */
    if (a->fd >= 0 && now - a->last_data > 6.0) { audio_stop(a); a->next_try = now + 1.0; }
    return got;
}

/* Scripted 8 s (4 bar, 120 BPM) loop: intro, build, full groove, peak with a cut before the repeat. */
static void fake_song(float t, float L, float raw[3]) {
    static const float key[4] = {0.55f, 0.80f, 1.00f, 0.85f};     /* per-bar loudness */
    static const float sn_amp[4] = {0.f, 0.55f, 1.f, 1.f}, hat_amp[4] = {0.f, 0.35f, 1.f, 1.f};
    t = fmodf(t, 8.f);
    float u = t * 0.5f, f = u - floorf(u);
    int bar = (int)u & 3;
    f = f * f * (3.f - 2.f * f);
    float g = lerpf(key[bar], key[(bar + 1) & 3], f);
    float bt = t * 2.f, bp = bt - floorf(bt);
    int beat = (int)bt & 7;
    float kick = beat == 7 ? 0.f : expf(-bp * 7.f);                  /* the cut: no kick on the last beat */
    float ghost = bar >= 2 ? 0.55f * expf(-fmodf(bt + 0.5f, 1.f) * 9.f) : 0.f;
    float sn = (beat & 1) ? sn_amp[bar] * expf(-bp * 9.f) : 0.f;
    float hat = hat_amp[bar] * expf(-fmodf(bt * 2.f, 1.f) * 14.f);
    float swell = 0.5f + 0.5f * sinf(t * (2.f * PI_F / 8.f) - 0.5f * PI_F);
    raw[0] = L * g * (0.10f + 0.20f * swell + 0.75f * (kick + ghost));
    raw[1] = L * g * (0.18f + 0.38f * swell + 0.30f * sn + 0.10f * sinf(t * 5.3f));
    raw[2] = L * g * (0.10f + 0.12f * swell + 0.35f * sn + 0.45f * hat);
}

static void analyze(audio_t *a, float dt, double now, double t_sim) {
    float raw[3] = {0, 0, 0};
    a->have_audio = (now - a->last_data) < 1.0 && a->fd >= 0;
    if (O.fake_audio) {
        /* synthetic music-like signal for snapshots / desktop testing */
        float t = (float)t_sim, L = O.fake_level;
        if (O.fake_song) fake_song(t, L, raw); else {
        float beat = fmodf(t * 2.0f, 1.0f);
        float kick = expf(-beat * 6.0f);
        float sn = expf(-fmodf(t * 2.0f + 0.5f, 1.0f) * 9.0f) * (fmodf(t, 1.0f) < 0.5f ? 0.f : 1.f);
        raw[0] = L * (0.15f + 0.85f * kick);
        raw[1] = L * (0.35f + 0.25f * sinf(t * 1.7f) + 0.3f * sn);
        raw[2] = L * (0.30f + 0.25f * sinf(t * 3.1f + 1.f) + 0.35f * sn);
        }
        a->have_audio = 1;
        for (int i = 0; i < 3; i++) a->norm[i] = clampf(raw[i], 0.f, 1.f);
    } else if (a->have_audio) {
        static float re[FFT_N], im[FFT_N];
        unsigned start = a->widx - FFT_N;
        for (int i = 0; i < FFT_N; i++) {
            re[i] = a->ring[(start + i) & (FFT_N * 2 - 1)] * fft_win[i];
            im[i] = 0.f;
        }
        fft(re, im);
        /* bin = 46.9 Hz. bass 47-235, mid 235-2k, high 2k-10k */
        static const int lo[3] = {1, 5, 43}, hi[3] = {5, 43, 214};
        for (int b = 0; b < 3; b++) {
            float s = 0;
            for (int k = lo[b]; k < hi[b]; k++) s += re[k] * re[k] + im[k] * im[k];
            float amp = sqrtf(s / (hi[b] - lo[b])) * (4.f / FFT_N); /* ~sine amplitude */
            if (b == 2) amp *= 1.6f;  /* highs carry less energy per bin */
            raw[b] = amp;
        }
        for (int b = 0; b < 3; b++) {
            float *pk = &a->peak[b];
            *pk *= expf(-dt / 10.f);                 /* slow auto-gain release */
            if (raw[b] > *pk) *pk = lerpf(*pk, raw[b], 0.35f);
            float ref = *pk < 0.0008f ? 0.0008f : *pk;
            float n = clampf(raw[b] / ref, 0.f, 1.f);
            a->norm[b] = sqrtf(n) * (raw[b] < 0.00015f ? raw[b] / 0.00015f : 1.f);
        }
    } else {
        for (int b = 0; b < 3; b++) a->norm[b] = 0.f;
    }
    float tgt[4] = { a->norm[0], a->norm[1], a->norm[2],
                     0.5f * a->norm[0] + 0.3f * a->norm[1] + 0.2f * a->norm[2] };
    static const float att[4] = {0.035f, 0.05f, 0.04f, 0.10f};
    static const float rel[4] = {0.32f, 0.28f, 0.20f, 0.60f};
    for (int i = 0; i < 4; i++) {
        float tc = tgt[i] > a->env[i] ? att[i] : rel[i];
        a->env[i] += (tgt[i] - a->env[i]) * (1.f - expf(-dt / tc));
    }
}

/* ------------------------------------------------------------------ */
/* JSON (tiny, bounded, tolerant)                                     */
/* ------------------------------------------------------------------ */
#define NP_MAX_FILE 65536
typedef struct {
    char source[32], state[16], title[512], artist[512], album[512], art[1024];
    double updated;
    int has_updated;
} np_t;

typedef struct { const char *s; size_t n, i; } jr_t;

static void j_ws(jr_t *j) {
    while (j->i < j->n && (j->s[j->i] == ' ' || j->s[j->i] == '\t' || j->s[j->i] == '\n' || j->s[j->i] == '\r')) j->i++;
}

static int hexv(int c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static size_t put_utf8(char *o, uint32_t cp) {
    if (cp < 0x80) { o[0] = (char)cp; return 1; }
    if (cp < 0x800) { o[0] = 0xC0 | (cp >> 6); o[1] = 0x80 | (cp & 63); return 2; }
    if (cp < 0x10000) { o[0] = 0xE0 | (cp >> 12); o[1] = 0x80 | ((cp >> 6) & 63); o[2] = 0x80 | (cp & 63); return 3; }
    o[0] = 0xF0 | (cp >> 18); o[1] = 0x80 | ((cp >> 12) & 63); o[2] = 0x80 | ((cp >> 6) & 63); o[3] = 0x80 | (cp & 63);
    return 4;
}

static int read_hex4(jr_t *j, uint32_t *out) {
    if (j->i + 4 > j->n) return 0;
    uint32_t v = 0;
    for (int k = 0; k < 4; k++) {
        int h = hexv(j->s[j->i + k]);
        if (h < 0) return 0;
        v = v * 16 + h;
    }
    j->i += 4; *out = v; return 1;
}

/* parse string at j->i (positioned on the opening quote). out may be NULL (skip). */
static int j_string(jr_t *j, char *out, size_t cap) {
    if (j->i >= j->n || j->s[j->i] != '"') return 0;
    j->i++;
    size_t o = 0;
    if (out && cap) out[0] = 0;
    while (j->i < j->n) {
        unsigned char c = (unsigned char)j->s[j->i++];
        if (c == '"') { if (out) out[o] = 0; return 1; }
        char tmp[4]; size_t tl = 0;
        if (c == '\\') {
            if (j->i >= j->n) return 0;
            char e = j->s[j->i++];
            switch (e) {
            case 'n': case 't': case 'r': case 'b': case 'f': tmp[0] = ' '; tl = 1; break;
            case '"': case '\\': case '/': tmp[0] = e; tl = 1; break;
            case 'u': {
                uint32_t cp;
                if (!read_hex4(j, &cp)) return 0;
                if (cp >= 0xD800 && cp < 0xDC00) {
                    uint32_t lo;
                    if (j->i + 1 < j->n && j->s[j->i] == '\\' && j->s[j->i + 1] == 'u') {
                        size_t save = j->i; j->i += 2;
                        if (read_hex4(j, &lo) && lo >= 0xDC00 && lo < 0xE000)
                            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                        else { j->i = save; cp = 0xFFFD; }
                    } else cp = 0xFFFD;
                } else if (cp >= 0xDC00 && cp < 0xE000) cp = 0xFFFD;
                if (cp < 0x20) cp = ' ';
                tl = put_utf8(tmp, cp);
                break;
            }
            default: return 0;
            }
        } else if (c < 0x20) { tmp[0] = ' '; tl = 1; }
        else { tmp[0] = (char)c; tl = 1; }
        if (out && o + tl < cap) { memcpy(out + o, tmp, tl); o += tl; }
    }
    return 0; /* unterminated */
}

static int j_skip(jr_t *j, int depth);

static int j_skip(jr_t *j, int depth) {
    if (depth > 16) return 0;
    j_ws(j);
    if (j->i >= j->n) return 0;
    char c = j->s[j->i];
    if (c == '"') return j_string(j, NULL, 0);
    if (c == '{' || c == '[') {
        char close = c == '{' ? '}' : ']';
        j->i++; j_ws(j);
        if (j->i < j->n && j->s[j->i] == close) { j->i++; return 1; }
        for (;;) {
            j_ws(j);
            if (c == '{') {
                if (!j_string(j, NULL, 0)) return 0;
                j_ws(j);
                if (j->i >= j->n || j->s[j->i++] != ':') return 0;
            }
            if (!j_skip(j, depth + 1)) return 0;
            j_ws(j);
            if (j->i >= j->n) return 0;
            char d = j->s[j->i++];
            if (d == ',') continue;
            return d == close;
        }
    }
    /* number / literal */
    size_t st = j->i;
    while (j->i < j->n && strchr("+-.0123456789eEtruefalsn", j->s[j->i]) && j->s[j->i]) j->i++;
    return j->i > st;
}

static int j_number(jr_t *j, double *out) {
    char b[64]; size_t k = 0;
    j_ws(j);
    while (j->i < j->n && k < 63 && strchr("+-.0123456789eE", j->s[j->i]) && j->s[j->i]) b[k++] = j->s[j->i++];
    b[k] = 0;
    if (!k) return 0;
    char *end; double v = strtod(b, &end);
    if (end == b || !isfinite(v)) return 0;
    *out = v; return 1;
}

/* sanitize to valid UTF-8 in-place (invalid bytes -> '?') */
static void utf8_clean(char *s) {
    unsigned char *p = (unsigned char *)s, *o = p;
    while (*p) {
        int n = 0; uint32_t cp = 0;
        if (*p < 0x80) { n = 1; cp = *p; }
        else if ((*p & 0xE0) == 0xC0) { n = 2; cp = *p & 0x1F; }
        else if ((*p & 0xF0) == 0xE0) { n = 3; cp = *p & 0x0F; }
        else if ((*p & 0xF8) == 0xF0) { n = 4; cp = *p & 0x07; }
        int ok = n > 0;
        for (int k = 1; ok && k < n; k++) {
            if ((p[k] & 0xC0) != 0x80) ok = 0; else cp = (cp << 6) | (p[k] & 0x3F);
        }
        if (ok && ((n == 2 && cp < 0x80) || (n == 3 && cp < 0x800) || (n == 4 && (cp < 0x10000 || cp > 0x10FFFF)) ||
                   (cp >= 0xD800 && cp < 0xE000))) ok = 0;
        if (ok) { for (int k = 0; k < n; k++) *o++ = p[k]; p += n; }
        else { *o++ = '?'; p++; while ((*p & 0xC0) == 0x80) p++; }
    }
    *o = 0;
}

/* returns 1 on success (object parsed, has a state) */
static int np_parse(const char *s, size_t n, np_t *r) {
    memset(r, 0, sizeof *r);
    jr_t j = { s, n, 0 };
    j_ws(&j);
    if (j.i >= n || s[j.i] != '{') return 0;
    j.i++; j_ws(&j);
    if (j.i < n && s[j.i] == '}') return 0;
    for (;;) {
        char key[64] = "";
        j_ws(&j);
        if (!j_string(&j, key, sizeof key)) return 0;
        j_ws(&j);
        if (j.i >= n || s[j.i++] != ':') return 0;
        j_ws(&j);
        char *dst = NULL; size_t cap = 0;
        if (!strcmp(key, "source")) { dst = r->source; cap = sizeof r->source; }
        else if (!strcmp(key, "state")) { dst = r->state; cap = sizeof r->state; }
        else if (!strcmp(key, "title")) { dst = r->title; cap = sizeof r->title; }
        else if (!strcmp(key, "artist")) { dst = r->artist; cap = sizeof r->artist; }
        else if (!strcmp(key, "album")) { dst = r->album; cap = sizeof r->album; }
        else if (!strcmp(key, "art")) { dst = r->art; cap = sizeof r->art; }
        if (dst && j.i < n && s[j.i] == '"') {
            if (!j_string(&j, dst, cap)) return 0;
        } else if (!strcmp(key, "updated") && j.i < n && s[j.i] != '"' && s[j.i] != '{' && s[j.i] != '[') {
            double v;
            if (j_number(&j, &v)) { r->updated = v; r->has_updated = 1; }
            else return 0;
        } else if (!j_skip(&j, 1)) return 0;
        j_ws(&j);
        if (j.i >= n) return 0;
        char d = s[j.i++];
        if (d == ',') continue;
        if (d == '}') break;
        return 0;
    }
    utf8_clean(r->source); utf8_clean(r->state); utf8_clean(r->title);
    utf8_clean(r->artist); utf8_clean(r->album);
    return r->state[0] != 0;
}

/* ------------------------------------------------------------------ */
/* now-playing directory poll                                         */
/* ------------------------------------------------------------------ */
typedef struct {
    int valid;       /* 1 playing, 2 paused */
    np_t np;
    time_t art_mtime;
    char key[2200];
} sel_t;

static const char *np_dir_resolve(void) {
    static char d[512];
    if (O.np_dir) return O.np_dir;
    const char *x = getenv("XDG_RUNTIME_DIR");
    if (x && *x && strlen(x) < 400) { snprintf(d, sizeof d, "%s/piplayer", x); return d; }
    return "/run/user/1000/piplayer";
}

static int read_small_file(const char *path, char *buf, size_t cap, size_t *len, double *mtime) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return 0;
    struct stat st;
    if (fstat(fd, &st) < 0 || !S_ISREG(st.st_mode) || st.st_size > (off_t)NP_MAX_FILE) { close(fd); return 0; }
    size_t tot = 0;
    for (;;) {
        ssize_t r = read(fd, buf + tot, cap - tot);
        if (r < 0) { if (errno == EINTR) continue; break; }
        if (r == 0) break;
        tot += r;
        if (tot >= cap) { close(fd); return 0; } /* too big */
    }
    close(fd);
    *len = tot; *mtime = (double)st.st_mtime;
    return 1;
}

static void np_poll(sel_t *out) {
    memset(out, 0, sizeof *out);
    const char *dir = np_dir_resolve();
    DIR *d = opendir(dir);
    if (!d) return;
    static char buf[NP_MAX_FILE + 1];
    double best_t[3] = {-1, -1, -1};
    np_t best[3];
    struct dirent *e;
    int seen = 0;
    while ((e = readdir(d)) && seen < 32) {
        const char *nm = e->d_name;
        size_t l = strlen(nm);
        if (strncmp(nm, "nowplaying-", 11) || l < 17 || strcmp(nm + l - 5, ".json")) continue;
        seen++;
        char path[1024];
        if (snprintf(path, sizeof path, "%s/%s", dir, nm) >= (int)sizeof path) continue;
        size_t len; double mt;
        if (!read_small_file(path, buf, NP_MAX_FILE, &len, &mt)) continue;
        np_t r;
        if (!np_parse(buf, len, &r)) continue;
        int cls = !strcmp(r.state, "playing") ? 1 : !strcmp(r.state, "paused") ? 2 : 0;
        if (!cls) continue;
        double t = r.has_updated && r.updated > 0 ? r.updated : mt;
        if (t > best_t[cls]) { best_t[cls] = t; best[cls] = r; }
    }
    closedir(d);
    int pick = best_t[1] >= 0 ? 1 : (best_t[2] >= 0 ? 2 : 0);
    if (!pick) return;
    out->valid = pick; out->np = best[pick];
    struct stat st;
    if (out->np.art[0] && stat(out->np.art, &st) == 0 && S_ISREG(st.st_mode)) out->art_mtime = st.st_mtime;
    else { out->np.art[0] = 0; }
    snprintf(out->key, sizeof out->key, "%s|%s|%s|%s|%ld", out->np.source, out->np.title, out->np.artist,
             out->np.art, (long)out->art_mtime);
}


/* ------------------------------------------------------------------ */
/* idle hint: device name + YouTube "link with TV code"               */
/* ------------------------------------------------------------------ */
/* Cast receiver writes one "<label>: <digits>" line per service (YouTube, then YouTube Music).
 * Returns 1 and fills out ("123 456 789 012") from the LAST line holding 8..16 digits. */
static int code_parse(const char *s, size_t n, char *out, size_t cap) {
    out[0] = 0;
    size_t i = 0;
    int found = 0;
    char best[40] = "";
    while (i < n) {
        size_t e = i;
        while (e < n && s[e] != '\n') e++;
        const char *line = s + i, *end = s + e;
        const char *colon = NULL;
        for (const char *p = line; p < end; p++) if (*p == ':') colon = p;
        const char *p = colon ? colon + 1 : line;
        char dg[24]; int nd = 0, bad = 0;
        for (; p < end; p++) {
            if (*p >= '0' && *p <= '9') { if (nd < 20) dg[nd++] = *p; else bad = 1; }
            else if (*p == ' ' || *p == '-' || *p == '\t' || *p == '\r') continue;
            else { bad = 1; break; }
        }
        if (!bad && nd >= 8 && nd <= 16) {
            size_t o = 0;
            for (int k = 0; k < nd && o + 2 < sizeof best; k++) {
                if (k && k % 3 == 0) best[o++] = ' ';
                best[o++] = dg[k];
            }
            best[o] = 0; found = 1;
        }
        i = e + 1;
    }
    if (found) snprintf(out, cap, "%s", best);
    return found;
}

static void code_poll(char *out, size_t cap) {
    out[0] = 0;
    const char *x = getenv("XDG_RUNTIME_DIR");
    char path[600];
    if (O.np_dir) snprintf(path, sizeof path, "%s/cast-pairing-code.txt", O.np_dir);
    else if (x && *x && strlen(x) < 400) snprintf(path, sizeof path, "%s/piplayer/cast-pairing-code.txt", x);
    else snprintf(path, sizeof path, "/run/user/1000/piplayer/cast-pairing-code.txt");
    static char b[2049];
    size_t len; double mt;
    if (!read_small_file(path, b, 2048, &len, &mt)) return;
    code_parse(b, len, out, cap);
}

static void device_name(char *out, size_t cap) {
    const char *e = getenv("PIPLAYER_NAME");
    char t[128] = "";
    if (e) snprintf(t, sizeof t, "%.100s", e);
    for (char *p = t; *p; p++) if ((unsigned char)*p < 0x20) *p = ' ';
    utf8_clean(t);
    char *a = t; while (*a == ' ') a++;
    size_t l = strlen(a); while (l && a[l - 1] == ' ') a[--l] = 0;
    snprintf(out, cap, "%s", *a ? a : "PiPlayer");
}

/* ------------------------------------------------------------------ */
/* GL helpers                                                         */
/* ------------------------------------------------------------------ */
static GLuint compile(GLenum type, const char *src) {
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &src, NULL);
    glCompileShader(s);
    GLint ok = 0; glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[2048]; glGetShaderInfoLog(s, sizeof log, NULL, log);
        fprintf(stderr, "shader compile failed: %s\n", log);
        return 0;
    }
    return s;
}

static GLuint program(const char *vs, const char *fs, const char *const *attribs, int na) {
    GLuint v = compile(GL_VERTEX_SHADER, vs), f = compile(GL_FRAGMENT_SHADER, fs);
    if (!v || !f) return 0;
    GLuint p = glCreateProgram();
    glAttachShader(p, v); glAttachShader(p, f);
    for (int i = 0; i < na; i++) glBindAttribLocation(p, i, attribs[i]);
    glLinkProgram(p);
    GLint ok = 0; glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[2048]; glGetProgramInfoLog(p, sizeof log, NULL, log);
        fprintf(stderr, "link failed: %s\n", log);
        return 0;
    }
    glDeleteShader(v); glDeleteShader(f);
    return p;
}

#define PREC "#ifdef GL_FRAGMENT_PRECISION_HIGH\nprecision highp float;\n#else\nprecision mediump float;\n#endif\n"

/* unit quad -> pixel rect */
static const char *VS_QUAD =
    "#version 100\n"
    "attribute vec2 aPos;\n"
    "uniform vec4 uRect; uniform vec2 uRes; uniform float uFlip;\n"
    "varying vec2 vUV;\n"
    "void main(){\n"
    "  vec2 px = uRect.xy + aPos*uRect.zw;\n"
    "  gl_Position = vec4(px.x/uRes.x*2.0-1.0, 1.0-px.y/uRes.y*2.0, 0.0, 1.0);\n"
    "  vUV = vec2(aPos.x, mix(aPos.y, 1.0-aPos.y, uFlip));\n"
    "}\n";

/* The nebula. Coordinates: orb radius == 1.0, box half-size 1.5. */
static const char *FS_NEBULA =
    "#version 100\n" PREC
    "uniform vec2 uSize;\n"
    "uniform float uTime, uBass, uMid, uHigh, uEnergy, uDim, uTwist, uBreath;\n"
    "float hash(vec2 p){ vec3 p3=fract(vec3(p.xyx)*.1031); p3+=dot(p3,p3.yzx+33.33); return fract((p3.x+p3.y)*p3.z); }\n"
    "float vnoise(vec2 p){\n"
    "  vec2 i=floor(p), f=fract(p); f=f*f*(3.0-2.0*f);\n"
    "  float a=hash(i), b=hash(i+vec2(1.0,0.0)), c=hash(i+vec2(0.0,1.0)), d=hash(i+vec2(1.0,1.0));\n"
    "  return mix(mix(a,b,f.x), mix(c,d,f.x), f.y);\n"
    "}\n"
    "const mat2 M = mat2(0.80,0.60,-0.60,0.80);\n"
    "float fbm3(vec2 p){ float a=.5, s=0.; for(int i=0;i<3;i++){ s+=a*vnoise(p); p=M*p*2.03+7.1; a*=.5; } return s/.875; }\n"
    "float fbm4(vec2 p){ float a=.5, s=0.; for(int i=0;i<4;i++){ s+=a*vnoise(p); p=M*p*2.03+7.1; a*=.5; } return s/.9375; }\n"
    "void main(){\n"
    "  vec2 p = (gl_FragCoord.xy/uSize - 0.5)*3.0;\n"
    "  float r0 = length(p);\n"
    "  float swell = 1.0 + 0.13*uBass + 0.025*uBreath;\n"
    "  p /= swell;\n"
    "  float r = length(p);\n"
    "  float t = uTime;\n"
    /* swirl: differential rotation + a smoothly varying twist near the core */
    "  float ang = t*0.10 + uTwist*exp(-r*r*4.5) + 1.1*(1.0-smoothstep(0.0,1.3,r));\n"
    "  float cs=cos(ang), sn=sin(ang);\n"
    "  vec2 q = vec2(p.x*cs-p.y*sn, p.x*sn+p.y*cs);\n"
    "  float turb = 0.9 + 0.55*uMid + 0.25*uHigh;\n"
    "  vec2 w1 = vec2(fbm3(q*1.6 + vec2(0.0, t*0.05)), fbm3(q*1.6 + vec2(5.2, 1.3 - t*0.04)));\n"
    "  vec2 w2 = vec2(fbm3(q*1.9 + 2.8*w1*turb + vec2(1.7, 9.2) + t*0.03), fbm3(q*1.9 + 2.8*w1*turb + vec2(8.3, 2.8) - t*0.03));\n"
    "  float f = fbm4(q*2.2 + 2.4*w2*turb + t*0.02);\n"
    /* ragged cloud boundary */
    "  float edge = r + (f-0.5)*0.62 + (w1.x-0.5)*0.25;\n"
    "  float body = 1.0 - smoothstep(0.30, 1.02, edge);\n"
    "  float dens = body*(0.30 + 1.15*f);\n"
    "  float ridge = 1.0 - abs(2.0*w2.y - 1.0); ridge = ridge*ridge*ridge;\n"
    "  vec3 deep = vec3(0.020,0.045,0.26);\n"
    "  vec3 viol = vec3(0.40,0.16,0.88);\n"
    "  vec3 cyan = vec3(0.25,0.62,1.00);\n"
    "  vec3 col = mix(deep, viol, smoothstep(0.25,0.85,w1.x));\n"
    "  col = mix(col, cyan, smoothstep(0.45,0.95,f)*0.75);\n"
    "  col *= dens*1.55;\n"
    "  col += vec3(0.55,0.62,1.0)*ridge*body*(0.22+0.20*uMid+0.18*uHigh);\n"
    "  col += vec3(0.7,0.8,1.0)*pow(f,5.0)*body*(0.35+0.5*uHigh);\n"
    /* luminous core + halo */
    "  float core = exp(-r*r*(15.0 - 4.0*uBass)) * (0.80 + 1.10*uBass + 0.10*uBreath);\n"
    "  float halo = exp(-r*r*2.4)*(0.17 + 0.12*uEnergy);\n"
    "  col += vec3(0.62,0.78,1.0)*core + vec3(0.30,0.28,0.95)*halo;\n"
    "  col += vec3(1.0,0.97,1.0)*exp(-r*r*70.0)*(0.55+0.5*uBass);\n"
    "  col *= (0.82 + 0.38*uEnergy) * uDim;\n"
    "  col = 1.0 - exp(-col*1.25);\n"
    "  col *= 1.0 - smoothstep(1.15, 1.48, r0);\n"
    "  gl_FragColor = vec4(col, 1.0);\n"
    "}\n";

/* upscale + dither */
static const char *FS_BLIT =
    "#version 100\n" PREC
    "uniform sampler2D uTex; uniform float uSeed;\n"
    "varying vec2 vUV;\n"
    "float h(vec2 p){ vec3 p3=fract(vec3(p.xyx)*.1031+uSeed); p3+=dot(p3,p3.yzx+33.33); return fract((p3.x+p3.y)*p3.z); }\n"
    "void main(){\n"
    "  vec3 c = texture2D(uTex, vUV).rgb;\n"
    "  float m = smoothstep(0.0, 0.03, max(c.r,max(c.g,c.b)));\n"
    "  c += (h(gl_FragCoord.xy)-0.5)*(1.5/255.0)*m;\n"
    "  gl_FragColor = vec4(max(c,0.0), 1.0);\n"
    "}\n";

/* overlay: text / art, premultiplied by shader, normal alpha blending */
static const char *FS_TEX =
    "#version 100\n" PREC
    "uniform sampler2D uTex; uniform float uAlpha; uniform float uRadius; uniform vec2 uPx;\n"
    "varying vec2 vUV;\n"
    "void main(){\n"
    "  vec4 c = texture2D(uTex, vUV);\n"
    "  float a = c.a;\n"
    "  if (uRadius > 0.0) {\n"
    "    vec2 q = abs(vUV-0.5)*uPx - (0.5*uPx - vec2(uRadius));\n"
    "    float d = length(max(q,0.0)) + min(max(q.x,q.y),0.0) - uRadius;\n"
    "    a *= clamp(0.5-d, 0.0, 1.0);\n"
    "  }\n"
    "  gl_FragColor = vec4(c.rgb, a*uAlpha);\n"
    "}\n";

/* stars as points: most are fine dots, a handful are bright with a soft halo and a colour tint */
static const char *VS_STAR =
    "#version 100\n"
    "attribute vec4 aStar; attribute float aSize;\n"
    "uniform float uTime, uHigh, uDim, uPx;\n"
    "varying vec3 vC; varying float vHalo;\n"
    "void main(){\n"
    "  float tw = 0.70 + 0.30*sin(uTime*(0.6+aSize*0.18) + aStar.z*6.2831);\n"
    "  float b = aStar.w*tw*(1.0+0.35*uHigh)*uDim;\n"
    "  float k = fract(aStar.z*37.17);\n"            /* tint: blue-white .. warm-white */
    "  vC = mix(vec3(0.62,0.78,1.0), vec3(1.0,0.90,0.72), smoothstep(0.55,0.95,k))*b;\n"
    "  vHalo = smoothstep(4.0, 9.0, aSize);\n"
    "  gl_Position = vec4(aStar.xy, 0.0, 1.0);\n"
    "  gl_PointSize = aSize*uPx;\n"
    "}\n";
static const char *FS_STAR =
    "#version 100\n" PREC
    "varying vec3 vC; varying float vHalo;\n"
    "void main(){\n"
    "  float d = length(gl_PointCoord-0.5)*2.0;\n"
    "  float fall = clamp(1.0-d, 0.0, 1.0);\n"
    "  float core = exp(-d*d*mix(9.0, 90.0, vHalo));\n"
    "  float halo = fall*fall*0.42*vHalo;\n"
    "  float a = core + halo;\n"
    "  gl_FragColor = vec4(mix(vC, vec3(1.0)*dot(vC, vec3(0.33)), 0.5*core*vHalo)*a*1.6, 1.0);\n"
    "}\n";

/* shooting star: glowing head, tapered fading tail. Varying vP = (px behind head, across -1..1) */
static const char *VS_STREAK =
    "#version 100\n"
    "attribute vec2 aPos;\n"
    "uniform vec2 uHead, uDir, uRes; uniform float uLen, uWidth;\n"
    "varying vec2 vP;\n"
    "void main(){\n"
    "  vec2 perp = vec2(-uDir.y, uDir.x);\n"
    "  float across = aPos.y*2.0-1.0;\n"
    "  float fw = uWidth*4.0;\n"                       /* room for the head glow ahead of the head */
    "  float back = aPos.x*(uLen+fw) - fw;\n"
    "  vec2 px = uHead - uDir*back + perp*across*uWidth*4.0;\n"
    "  gl_Position = vec4(px.x/uRes.x*2.0-1.0, 1.0-px.y/uRes.y*2.0, 0.0, 1.0);\n"
    "  vP = vec2(back, across);\n"
    "}\n";
static const char *FS_STREAK =
    "#version 100\n" PREC
    "uniform float uAlpha, uLen, uWidth; varying vec2 vP;\n"
    "void main(){\n"
    "  float t = clamp(vP.x/uLen, 0.0, 1.0);\n"
    "  float ac = abs(vP.y)*4.0;\n"                    /* in units of uWidth */
    "  float taper = mix(1.0, 0.25, t);\n"
    "  float line = exp(-ac*ac/(taper*taper*1.2));\n"
    "  float glow = exp(-ac*ac/(taper*taper*7.0))*0.35;\n"
    "  float along = pow(1.0-t, 1.7)*smoothstep(-uWidth, uWidth*1.5, vP.x);\n"
    "  vec2 hv = vec2(vP.x, vP.y*uWidth*4.0)/uWidth;\n"
    "  float head = exp(-dot(hv,hv)/5.0);\n"
    "  vec3 tail = mix(vec3(0.50,0.68,1.0), vec3(0.95,0.97,1.0), pow(1.0-t, 3.0));\n"
    "  vec3 c = tail*(line*1.15+glow)*along + vec3(1.0,0.97,0.92)*head*1.4;\n"
    "  gl_FragColor = vec4(c*uAlpha, 1.0);\n"
    "}\n";

/* ------------------------------------------------------------------ */
/* program state                                                      */
/* ------------------------------------------------------------------ */
typedef struct { GLuint prog; GLint u[16]; } prog_t;

static prog_t P_neb, P_blit, P_tex, P_star, P_streak;
static GLuint vbo_quad, vbo_star;
static GLuint fbo, fbo_tex;
static int fbo_side = 0;
#define NSTARS 1500

#define UL(pr, name) glGetUniformLocation((pr).prog, name)

static int fbo_resize(int side) {
    if (side == fbo_side && fbo) return 1;
    if (!fbo_tex) glGenTextures(1, &fbo_tex);
    glBindTexture(GL_TEXTURE_2D, fbo_tex);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, side, side, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    if (!fbo) glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, fbo_tex, 0);
    GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    if (st != GL_FRAMEBUFFER_COMPLETE) { fprintf(stderr, "FBO incomplete 0x%x\n", st); return 0; }
    fbo_side = side;
    return 1;
}

static int gl_init(void) {
    static const char *qa[] = {"aPos"};
    static const char *sa[] = {"aStar", "aSize"};
    P_neb.prog = program(VS_QUAD, FS_NEBULA, qa, 1);
    P_blit.prog = program(VS_QUAD, FS_BLIT, qa, 1);
    P_tex.prog = program(VS_QUAD, FS_TEX, qa, 1);
    P_star.prog = program(VS_STAR, FS_STAR, sa, 2);
    P_streak.prog = program(VS_STREAK, FS_STREAK, qa, 1);
    if (!P_neb.prog || !P_blit.prog || !P_tex.prog || !P_star.prog || !P_streak.prog) return 0;

    P_neb.u[0] = UL(P_neb, "uRect"); P_neb.u[1] = UL(P_neb, "uRes"); P_neb.u[2] = UL(P_neb, "uFlip");
    P_neb.u[3] = UL(P_neb, "uSize"); P_neb.u[4] = UL(P_neb, "uTime"); P_neb.u[5] = UL(P_neb, "uBass");
    P_neb.u[6] = UL(P_neb, "uMid"); P_neb.u[7] = UL(P_neb, "uHigh"); P_neb.u[8] = UL(P_neb, "uEnergy");
    P_neb.u[9] = UL(P_neb, "uDim"); P_neb.u[10] = UL(P_neb, "uTwist"); P_neb.u[11] = UL(P_neb, "uBreath");
    P_blit.u[0] = UL(P_blit, "uRect"); P_blit.u[1] = UL(P_blit, "uRes"); P_blit.u[2] = UL(P_blit, "uFlip");
    P_blit.u[3] = UL(P_blit, "uTex"); P_blit.u[4] = UL(P_blit, "uSeed");
    P_tex.u[0] = UL(P_tex, "uRect"); P_tex.u[1] = UL(P_tex, "uRes"); P_tex.u[2] = UL(P_tex, "uFlip");
    P_tex.u[3] = UL(P_tex, "uTex"); P_tex.u[4] = UL(P_tex, "uAlpha"); P_tex.u[5] = UL(P_tex, "uRadius");
    P_tex.u[6] = UL(P_tex, "uPx");
    P_star.u[0] = UL(P_star, "uTime"); P_star.u[1] = UL(P_star, "uHigh"); P_star.u[2] = UL(P_star, "uDim");
    P_star.u[3] = UL(P_star, "uPx");
    P_streak.u[0] = UL(P_streak, "uHead"); P_streak.u[1] = UL(P_streak, "uDir"); P_streak.u[2] = UL(P_streak, "uRes");
    P_streak.u[3] = UL(P_streak, "uLen"); P_streak.u[4] = UL(P_streak, "uWidth"); P_streak.u[5] = UL(P_streak, "uAlpha");

    static const float quad[8] = {0, 0, 1, 0, 0, 1, 1, 1};
    glGenBuffers(1, &vbo_quad);
    glBindBuffer(GL_ARRAY_BUFFER, vbo_quad);
    glBufferData(GL_ARRAY_BUFFER, sizeof quad, quad, GL_STATIC_DRAW);

    /* stars: x,y,phase,brightness, size */
    static float st[NSTARS * 5];
    uint32_t save = rng_state; rng_state = 0xC0FFEE11u;
    for (int i = 0; i < NSTARS; i++) {
        float b = rndf();
        float x = rndf() * 2 - 1, y = rndf() * 2 - 1;
        /* keep the big haloed stars off the orb so it stays the focal point */
        while (b > 0.93f && hypotf(x * 1.6f, y) < 0.62f) { x = rndf() * 2 - 1; y = rndf() * 2 - 1; }
        st[i * 5 + 0] = x;
        st[i * 5 + 1] = y;
        st[i * 5 + 2] = rndf();
        st[i * 5 + 3] = 0.32f + 0.68f * b * b + 0.1f * rndf();
        st[i * 5 + 4] = b > 0.975f ? 22.f : (b > 0.93f ? 13.f : (b > 0.7f ? 3.2f : 2.2f));
    }
    rng_state = save;
    glGenBuffers(1, &vbo_star);
    glBindBuffer(GL_ARRAY_BUFFER, vbo_star);
    glBufferData(GL_ARRAY_BUFFER, sizeof st, st, GL_STATIC_DRAW);
    glDisable(GL_DEPTH_TEST); glDisable(GL_CULL_FACE); glDisable(GL_DITHER);
    return 1;
}

static void bind_quad(void) {
    glBindBuffer(GL_ARRAY_BUFFER, vbo_quad);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, 0);
    glDisableVertexAttribArray(1);
}
static void draw_quad(void) { glDrawArrays(GL_TRIANGLE_STRIP, 0, 4); }

/* ------------------------------------------------------------------ */
/* text / overlay                                                     */
/* ------------------------------------------------------------------ */
typedef struct { GLuint tex; int w, h; } tex_t;

static tex_t tex_from_surface(SDL_Surface *s) {
    tex_t t = {0, 0, 0};
    if (!s) return t;
    SDL_Surface *c = SDL_ConvertSurfaceFormat(s, SDL_PIXELFORMAT_RGBA32, 0);
    if (!c) return t;
    glGenTextures(1, &t.tex);
    glBindTexture(GL_TEXTURE_2D, t.tex);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    if (SDL_MUSTLOCK(c)) SDL_LockSurface(c);
    /* repack if pitch != w*4 */
    if (c->pitch == c->w * 4) {
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, c->w, c->h, 0, GL_RGBA, GL_UNSIGNED_BYTE, c->pixels);
    } else {
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, c->w, c->h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
        for (int y = 0; y < c->h; y++)
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, y, c->w, 1, GL_RGBA, GL_UNSIGNED_BYTE, (uint8_t *)c->pixels + (size_t)y * c->pitch);
    }
    if (SDL_MUSTLOCK(c)) SDL_UnlockSurface(c);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    t.w = c->w; t.h = c->h;
    SDL_FreeSurface(c);
    return t;
}
static void tex_free(tex_t *t) { if (t->tex) glDeleteTextures(1, &t->tex); t->tex = 0; t->w = t->h = 0; }

static TTF_Font *f_title, *f_artist, *f_title_cjk, *f_artist_cjk, *f_small, *f_name, *f_label;
static int have_fonts = 0;

static TTF_Font *open_first(const char *const *paths, int px) {
    for (; *paths; paths++) {
        if (access(*paths, R_OK) == 0) {
            TTF_Font *f = TTF_OpenFont(*paths, px);
            if (f) return f;
        }
    }
    return NULL;
}

static void fonts_open(int H) {
    static const char *title_p[] = {"/usr/share/fonts/opentype/inter/Inter-Medium.otf",
        "/usr/share/fonts/truetype/inter/InterVariable.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", NULL};
    static const char *art_p[] = {"/usr/share/fonts/opentype/inter/Inter-Regular.otf",
        "/usr/share/fonts/truetype/inter/InterVariable.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", NULL};
    static const char *cjk_p[] = {"/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf",
        "/usr/share/fonts-droid-fallback/truetype/DroidSansFallback.ttf", NULL};
    int tp = (int)(H * 0.031f), ap = (int)(H * 0.021f);
    if (tp < 12) tp = 12;
    if (ap < 10) ap = 10;
    f_title = open_first(title_p, tp);
    f_artist = open_first(art_p, ap);
    { int sp = (int)(H * 0.0175f); f_small = open_first(art_p, sp < 9 ? 9 : sp); }
    { int np_ = (int)(H * 0.046f); f_name = open_first(title_p, np_ < 14 ? 14 : np_); }
    { int lp = (int)(H * 0.0215f); f_label = open_first(title_p, lp < 10 ? 10 : lp); }
    f_title_cjk = open_first(cjk_p, tp);
    f_artist_cjk = open_first(cjk_p, ap);
    have_fonts = f_title && f_artist && f_small && f_name && f_label;
    if (!have_fonts) fprintf(stderr, "orb: no usable font found; overlay text disabled\n");
}

static int cp_is_wide(const unsigned char *p) { return *p >= 0xE3; } /* U+3000+ and astral: use CJK font */

/* split into runs of the same font class; returns number of runs (max 64). */
typedef struct { const char *s; int len; int wide; } run_t;
static int split_runs(const char *t, run_t *r, int max) {
    int n = 0;
    const unsigned char *p = (const unsigned char *)t;
    while (*p && n < max) {
        const unsigned char *st = p;
        int wd = cp_is_wide(p);
        do { p++; while ((*p & 0xC0) == 0x80) p++; } while (*p && cp_is_wide(p) == wd);
        r[n].s = (const char *)st; r[n].len = (int)(p - st); r[n].wide = wd; n++;
    }
    return n;
}

static int measure(const char *t, TTF_Font *f, TTF_Font *cjk, int *hout) {
    run_t r[64]; int n = split_runs(t, r, 64), tot = 0, hh = 0;
    for (int i = 0; i < n; i++) {
        char b[1130]; int l = r[i].len < 1129 ? r[i].len : 1129;
        memcpy(b, r[i].s, l); b[l] = 0;
        TTF_Font *ff = r[i].wide && cjk ? cjk : f;
        int w, h;
        if (TTF_SizeUTF8(ff, b, &w, &h) != 0) return -1;
        tot += w; if (h > hh) hh = h;
    }
    *hout = hh;
    return tot;
}

/* render a single-line string (mixed fonts), truncated with an ellipsis to max_w pixels */
static tex_t render_line(const char *text, TTF_Font *f, TTF_Font *cjk, int max_w, SDL_Color col) {
    tex_t none = {0, 0, 0};
    if (!text[0] || !f) return none;
    char buf[1140], tmp[1130];
    snprintf(buf, sizeof buf, "%s", text);
    int h = 0, w = measure(buf, f, cjk, &h);
    if (w < 0) return none;
    int len = (int)strlen(buf), guard = 0;
    while (w > max_w && len > 1 && guard++ < 1100) {
        len--;
        while (len > 0 && ((unsigned char)buf[len] & 0xC0) == 0x80) len--;
        buf[len] = 0;
        snprintf(tmp, sizeof tmp, "%s\xE2\x80\xA6", buf);
        w = measure(tmp, f, cjk, &h);
        if (w < 0) return none;
        if (w <= max_w) { snprintf(buf, sizeof buf, "%s", tmp); break; }
    }
    if (w <= 0 || h <= 0 || w > 8192) return none;
    SDL_Surface *dst = SDL_CreateRGBSurfaceWithFormat(0, w, h, 32, SDL_PIXELFORMAT_RGBA32);
    if (!dst) return none;
    SDL_FillRect(dst, NULL, 0);
    run_t r[64]; int n = split_runs(buf, r, 64), x = 0;
    for (int i = 0; i < n; i++) {
        char b[1130]; int l = r[i].len < 1129 ? r[i].len : 1129;
        memcpy(b, r[i].s, l); b[l] = 0;
        TTF_Font *ff = r[i].wide && cjk ? cjk : f;
        SDL_Surface *s = TTF_RenderUTF8_Blended(ff, b, col);
        if (!s) continue;
        SDL_SetSurfaceBlendMode(s, SDL_BLENDMODE_NONE);
        SDL_Rect d = {x, (h - s->h) / 2, 0, 0};
        SDL_BlitSurface(s, NULL, dst, &d);
        x += s->w;
        SDL_FreeSurface(s);
    }
    tex_t t = tex_from_surface(dst);
    SDL_FreeSurface(dst);
    return t;
}

static tex_t load_art(const char *path, int target) {
    tex_t none = {0, 0, 0};
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size > 8 * 1024 * 1024 || st.st_size < 16) return none;
    SDL_RWops *rw = SDL_RWFromFile(path, "rb");
    if (!rw) return none;
    if (!IMG_isJPG(rw) && !IMG_isPNG(rw)) { SDL_RWclose(rw); return none; }
    SDL_Surface *img = IMG_Load_RW(rw, 1);
    if (!img) return none;
    int side = img->w < img->h ? img->w : img->h;
    if (side < 1 || img->w > 16384 || img->h > 16384) { SDL_FreeSurface(img); return none; }
    SDL_Rect src = {(img->w - side) / 2, (img->h - side) / 2, side, side};
    SDL_Surface *dst = SDL_CreateRGBSurfaceWithFormat(0, target, target, 32, SDL_PIXELFORMAT_RGBA32);
    tex_t t = none;
    if (dst) {
        SDL_SetSurfaceBlendMode(img, SDL_BLENDMODE_NONE);
        SDL_Rect dr = {0, 0, target, target};
        if (SDL_BlitScaled(img, &src, dst, &dr) == 0) t = tex_from_surface(dst);
        SDL_FreeSurface(dst);
    }
    SDL_FreeSurface(img);
    return t;
}

/* ------------------------------------------------------------------ */
/* idle "how to connect" panel                                        */
/* ------------------------------------------------------------------ */
/* Shown after a few idle seconds: the device name on top, one small column per way to
 * connect along the bottom. A column only exists when that service is installed, so a
 * stripped-down image just shows fewer columns (or only the name). */
enum { SRC_YOUTUBE, SRC_SPOTIFY, SRC_AIRPLAY, SRC_BLUETOOTH, SRC_UPNP, SRC_BROWSER, SRC_COUNT };
static const char *const SRC_KEY[SRC_COUNT] = {"youtube", "spotify", "airplay", "bluetooth", "upnp", "browser"};

static int unit_installed(const char *name) {
    static const char *const dirs[] = {"/etc/systemd/user", "/etc/systemd/system",
                                       "/usr/lib/systemd/user", "/usr/lib/systemd/system", NULL};
    char p[300];
    for (int i = 0; dirs[i]; i++) {
        snprintf(p, sizeof p, "%s/%s.service", dirs[i], name);
        if (access(p, F_OK) == 0) return 1;
    }
    return 0;
}

/* Tiny bounded lookup of `"key": true|false` in a small JSON-ish buffer (NUL-terminated).
 * Returns 1/0, or -1 when the key is absent or not a boolean. */
static int json_flag(const char *buf, const char *key) {
    char pat[40];
    snprintf(pat, sizeof pat, "\"%.30s\"", key);
    const char *p = strstr(buf, pat);
    if (!p) return -1;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    if (*p != ':') return -1;
    p++;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    if (!strncmp(p, "true", 4)) return 1;
    if (!strncmp(p, "false", 5)) return 0;
    return -1;
}

static int np_file_exists(const char *name) {
    char path[640];
    snprintf(path, sizeof path, "%s/%s", np_dir_resolve(), name);
    return access(path, F_OK) == 0;
}

static int read_np_file(const char *name, char *buf, size_t cap) {
    char path[640];
    snprintf(path, sizeof path, "%s/%s", np_dir_resolve(), name);
    size_t len = 0; double mt;
    buf[0] = 0;
    if (!read_small_file(path, buf, cap - 1, &len, &mt)) return 0;
    buf[len] = 0;
    return 1;
}

/* Which sources to list. $XDG_RUNTIME_DIR/piplayer/sources.json (`{"spotify":true,...}`)
 * wins when it names a source; otherwise the installed units decide (Spotify and UPnP: their live
 * up-<source>.json marker, written only while the receiver is actually up). The browser entry also
 * needs a keyboard (input.json written by piplayer-input). Returns a bitmask. */
static unsigned sources_detect(void) {
    static char sj[1025], ij[1025];
    int have_s = read_np_file("sources.json", sj, sizeof sj);
    int have_i = read_np_file("input.json", ij, sizeof ij);
    unsigned m = 0;
    for (int k = 0; k < SRC_COUNT; k++) {
        int v = have_s ? json_flag(sj, SRC_KEY[k]) : -1;
        if (v < 0) {
            switch (k) {
            case SRC_YOUTUBE:   v = access("/opt/piplayer/cast", F_OK) == 0; break;
            /* receivers that publish up-<source>.json only while they are really up: no file, no entry */
            case SRC_SPOTIFY:   v = np_file_exists("up-spotify.json"); break;
            case SRC_AIRPLAY:   v = unit_installed("piplayer-shairport"); break;
            case SRC_BLUETOOTH: v = unit_installed("piplayer-bt-agent"); break;
            case SRC_UPNP:      v = np_file_exists("up-upnp.json"); break;
            case SRC_BROWSER:   v = unit_installed("piplayer-browser"); break;
            default: v = 0;
            }
        }
        if (k == SRC_BROWSER) v = v && have_i && json_flag(ij, "keyboard") == 1;
        if (v) m |= 1u << k;
    }
    return m;
}

/* "piplayer.local  ·  192.168.1.23" for the SSH-minded; empty when nothing is known. */
static void net_line(char *out, size_t cap) {
    char host[80] = "", ip[48] = "";
    if (gethostname(host, sizeof host - 1) != 0) host[0] = 0;
    host[sizeof host - 1] = 0;
    for (char *p = host; *p; p++) if ((unsigned char)*p < 0x21 || (unsigned char)*p > 0x7e) { *p = 0; break; }
    if (host[0] && !strchr(host, '.') && strlen(host) < 60) strcat(host, ".local");
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) == 0) {
        for (struct ifaddrs *i = ifa; i; i = i->ifa_next) {
            if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || !(i->ifa_flags & IFF_UP) || (i->ifa_flags & IFF_LOOPBACK)) continue;
            if (!strncmp(i->ifa_name, "docker", 6) || !strncmp(i->ifa_name, "veth", 4) || !strncmp(i->ifa_name, "br-", 3)) continue;
            struct in_addr a = ((struct sockaddr_in *)i->ifa_addr)->sin_addr;
            if (!inet_ntop(AF_INET, &a, ip, sizeof ip)) ip[0] = 0;
            if (ip[0]) break;
        }
        freeifaddrs(ifa);
    }
    if (host[0] && ip[0]) snprintf(out, cap, "%s  \xC2\xB7  %s", host, ip);
    else snprintf(out, cap, "%s", host[0] ? host : ip);
}

/* ---- tiny vector glyph rasteriser: monochrome icons, analytic anti-aliasing ---- */
#define GLY_MAX 128
static float gly[GLY_MAX * GLY_MAX];
static int gly_n;

static float sd_seg(float px, float py, float x0, float y0, float x1, float y1) {
    float dx = x1 - x0, dy = y1 - y0;
    float t = ((px - x0) * dx + (py - y0) * dy) / (dx * dx + dy * dy + 1e-9f);
    t = clampf(t, 0.f, 1.f);
    return hypotf(px - (x0 + t * dx), py - (y0 + t * dy));
}
/* every primitive passes a signed-ish distance field `d` (<0 inside) through here */
static void gly_put(int x, int y, float d) {
    float c = clampf(0.5f - d * gly_n, 0.f, 1.f);
    float *v = &gly[y * gly_n + x];
    if (c > *v) *v = c;
}
#define GLY_LOOP for (int y = 0; y < gly_n; y++) for (int x = 0; x < gly_n; x++) { \
    float px = (x + 0.5f) / gly_n, py = (y + 0.5f) / gly_n;
#define GLY_END }
static void g_seg(float x0, float y0, float x1, float y1, float w) {
    GLY_LOOP gly_put(x, y, sd_seg(px, py, x0, y0, x1, y1) - w * 0.5f); GLY_END
}
static void g_path(const float *pt, int n, float w) { for (int i = 0; i + 1 < n; i++) g_seg(pt[2*i], pt[2*i+1], pt[2*i+2], pt[2*i+3], w); }
static void g_disc(float cx, float cy, float r) {
    GLY_LOOP gly_put(x, y, hypotf(px - cx, py - cy) - r); GLY_END
}
static void g_ring(float cx, float cy, float r, float w) {
    GLY_LOOP gly_put(x, y, fabsf(hypotf(px - cx, py - cy) - r) - w * 0.5f); GLY_END
}
/* arc from angle a0 to a1 (radians, y down, a1 > a0) */
static void g_arc(float cx, float cy, float r, float a0, float a1, float w) {
    GLY_LOOP
        float ang = atan2f(py - cy, px - cx);
        while (ang < a0) ang += 2 * PI_F;
        float d;
        if (ang <= a1) d = fabsf(hypotf(px - cx, py - cy) - r);
        else {
            float d0 = hypotf(px - (cx + r * cosf(a0)), py - (cy + r * sinf(a0)));
            float d1 = hypotf(px - (cx + r * cosf(a1)), py - (cy + r * sinf(a1)));
            d = d0 < d1 ? d0 : d1;
        }
        gly_put(x, y, d - w * 0.5f);
    GLY_END
}
static void g_ellipse(float cx, float cy, float a, float b, float w) {
    float m = a < b ? a : b;
    GLY_LOOP
        float q = hypotf((px - cx) / a, (py - cy) / b);
        gly_put(x, y, fabsf(q - 1.f) * m - w * 0.5f);
    GLY_END
}
static void g_rrect(float x0, float y0, float x1, float y1, float r, float w) {
    float hx = (x1 - x0) * 0.5f, hy = (y1 - y0) * 0.5f, cx = x0 + hx, cy = y0 + hy;
    GLY_LOOP
        float qx = fabsf(px - cx) - (hx - r), qy = fabsf(py - cy) - (hy - r);
        float d = hypotf(fmaxf(qx, 0.f), fmaxf(qy, 0.f)) + fminf(fmaxf(qx, qy), 0.f) - r;
        gly_put(x, y, fabsf(d) - w * 0.5f);
    GLY_END
}
static void g_tri(float x0, float y0, float x1, float y1, float x2, float y2) {
    float vx[3] = {x0, x1, x2}, vy[3] = {y0, y1, y2};
    float gx = (x0 + x1 + x2) / 3, gy = (y0 + y1 + y2) / 3;
    GLY_LOOP
        float sd = -1e9f;
        for (int i = 0; i < 3; i++) {
            int j = (i + 1) % 3;
            float ex = vx[j] - vx[i], ey = vy[j] - vy[i], l = hypotf(ex, ey) + 1e-9f;
            float nx = ey / l, ny = -ex / l;
            if ((gx - vx[i]) * nx + (gy - vy[i]) * ny > 0) { nx = -nx; ny = -ny; }
            float d = (px - vx[i]) * nx + (py - vy[i]) * ny;
            if (d > sd) sd = d;
        }
        gly_put(x, y, sd);
    GLY_END
}

/* One icon per source, drawn on a unit square. Generic shapes only (no brand marks). */
static tex_t glyph_make(int kind, int px, SDL_Color col) {
    tex_t none = {0, 0, 0};
    if (px < 8) px = 8;
    if (px > GLY_MAX) px = GLY_MAX;
    gly_n = px;
    memset(gly, 0, sizeof(float) * px * px);
    const float w = 0.085f;
    switch (kind) {
    case SRC_YOUTUBE: {                       /* cast: screen + radiating arcs */
        float p[] = {0.08f, 0.40f, 0.08f, 0.22f, 0.92f, 0.22f, 0.92f, 0.78f, 0.44f, 0.78f};
        g_path(p, 5, w);
        g_arc(0.08f, 0.78f, 0.20f, -PI_F * 0.5f, 0.f, w);
        g_arc(0.08f, 0.78f, 0.38f, -PI_F * 0.5f, 0.f, w);
        g_disc(0.10f, 0.76f, 0.05f);
        break; }
    case SRC_SPOTIFY:                         /* a speaker */
        g_rrect(0.26f, 0.08f, 0.74f, 0.92f, 0.09f, w);
        g_ring(0.5f, 0.62f, 0.17f, w);
        g_disc(0.5f, 0.27f, 0.055f);
        break;
    case SRC_AIRPLAY: {                       /* screen with a pointer below */
        float p[] = {0.30f, 0.72f, 0.12f, 0.72f, 0.12f, 0.16f, 0.88f, 0.16f, 0.88f, 0.72f, 0.70f, 0.72f};
        g_path(p, 6, w);
        g_tri(0.5f, 0.54f, 0.24f, 0.90f, 0.76f, 0.90f);
        break; }
    case SRC_BLUETOOTH: {                     /* the classic angular rune */
        float p[] = {0.27f, 0.30f, 0.72f, 0.69f, 0.50f, 0.90f, 0.50f, 0.10f, 0.72f, 0.31f, 0.27f, 0.70f};
        g_path(p, 6, w * 1.05f);
        break; }
    case SRC_UPNP:                            /* three linked nodes */
        g_seg(0.22f, 0.5f, 0.78f, 0.22f, w * 0.8f);
        g_seg(0.22f, 0.5f, 0.78f, 0.78f, w * 0.8f);
        g_disc(0.22f, 0.5f, 0.12f); g_disc(0.78f, 0.22f, 0.12f); g_disc(0.78f, 0.78f, 0.12f);
        break;
    case SRC_BROWSER:                         /* globe */
        g_ring(0.5f, 0.5f, 0.40f, w * 0.9f);
        g_ellipse(0.5f, 0.5f, 0.17f, 0.40f, w * 0.8f);
        g_seg(0.10f, 0.5f, 0.90f, 0.5f, w * 0.8f);
        g_seg(0.17f, 0.30f, 0.83f, 0.30f, w * 0.7f);
        g_seg(0.17f, 0.70f, 0.83f, 0.70f, w * 0.7f);
        break;
    default: return none;
    }
    SDL_Surface *s = SDL_CreateRGBSurfaceWithFormat(0, px, px, 32, SDL_PIXELFORMAT_RGBA32);
    if (!s) return none;
    uint8_t *d = s->pixels;
    for (int y = 0; y < px; y++)
        for (int x = 0; x < px; x++) {
            uint8_t *q = d + (size_t)y * s->pitch + x * 4;
            q[0] = col.r; q[1] = col.g; q[2] = col.b; q[3] = (uint8_t)(gly[y * px + x] * 255.f + 0.5f);
        }
    tex_t t = tex_from_surface(s);
    SDL_FreeSurface(s);
    return t;
}

typedef struct { int kind; tex_t glyph, title, d1, d2; } pentry_t;
typedef struct {
    pentry_t e[SRC_COUNT];
    int n;
    tex_t name, host;
    char sig[1200];
} panel_t;


static void panel_free(panel_t *p) {
    for (int i = 0; i < SRC_COUNT; i++) { tex_free(&p->e[i].glyph); tex_free(&p->e[i].title); tex_free(&p->e[i].d1); tex_free(&p->e[i].d2); }
    tex_free(&p->name); tex_free(&p->host);
    p->n = 0; p->sig[0] = 0;
}

/* (Re)build the panel's textures when anything it shows has changed. */
static void panel_build(panel_t *p, unsigned mask, const char *name, const char *code, const char *net, int W, int H) {
    char sig[1200];
    snprintf(sig, sizeof sig, "%u|%d|%d|%s|%s|%s", mask, W, H, name, code, net);
    if (p->sig[0] && !strcmp(sig, p->sig)) return;
    panel_free(p);
    snprintf(p->sig, sizeof p->sig, "%s", sig);
    SDL_Color c_name = {226, 233, 252, 255}, c_host = {128, 142, 182, 255};
    SDL_Color c_gly = {160, 175, 214, 255}, c_t = {206, 215, 241, 255}, c_d = {158, 172, 211, 255}, c_x = {124, 137, 177, 255};
    int maxw = (int)(W * 0.158f) - (int)(W * 0.008f);
    p->name = render_line(name, f_name, f_artist_cjk, (int)(W * 0.7f), c_name);
    p->host = render_line(net, f_small, NULL, (int)(W * 0.7f), c_host);
    int gpx = (int)(H * 0.040f + 0.5f);
    for (int k = 0; k < SRC_COUNT; k++) {
        if (!(mask & (1u << k))) continue;
        char t[64], d1[300], d2[100] = "";
        switch (k) {
        case SRC_YOUTUBE:
            snprintf(t, sizeof t, "YouTube Music");
            snprintf(d1, sizeof d1, "Cast \xE2\x86\x92 %s", name);
            if (code[0]) snprintf(d2, sizeof d2, "TV code  %s", code);
            break;
        case SRC_SPOTIFY:
            snprintf(t, sizeof t, "Spotify");
            snprintf(d1, sizeof d1, "Devices \xE2\x86\x92 %s", name);
            snprintf(d2, sizeof d2, "Premium");
            break;
        case SRC_AIRPLAY:
            snprintf(t, sizeof t, "AirPlay");
            snprintf(d1, sizeof d1, "Choose %s", name);
            break;
        case SRC_BLUETOOTH:
            snprintf(t, sizeof t, "Bluetooth");
            snprintf(d1, sizeof d1, "Pair with %s", name);
            break;
        case SRC_UPNP:
            snprintf(t, sizeof t, "UPnP / DLNA");
            snprintf(d1, sizeof d1, "Select %s", name);
            snprintf(d2, sizeof d2, "BubbleUPnP, Plex\xE2\x80\xA6");
            break;
        default:
            snprintf(t, sizeof t, "Browser");
            snprintf(d1, sizeof d1, "Press any key");
            break;
        }
        pentry_t *e = &p->e[p->n++];
        e->kind = k;
        e->glyph = glyph_make(k, gpx, c_gly);
        e->title = render_line(t, f_label, NULL, maxw, c_t);
        e->d1 = render_line(d1, f_small, f_artist_cjk, maxw, c_d);
        e->d2 = render_line(d2, f_small, NULL, maxw, c_x);
    }
}

static void panel_quad(const tex_t *t, float x, float y, float a) {
    if (!t->tex) return;
    glBindTexture(GL_TEXTURE_2D, t->tex);
    glUniform4f(P_tex.u[0], floorf(x), floorf(y), (float)t->w, (float)t->h);
    glUniform1f(P_tex.u[4], a);
    draw_quad();
}

static void panel_draw(const panel_t *p, int W, int H, float a) {
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    glUseProgram(P_tex.prog);
    bind_quad();
    glActiveTexture(GL_TEXTURE0);
    glUniform1i(P_tex.u[3], 0);
    glUniform2f(P_tex.u[1], (float)W, (float)H);
    glUniform1f(P_tex.u[2], 0.f); glUniform1f(P_tex.u[5], 0.f);
    /* device name on top, host/IP just under it */
    float y = H * 0.060f;
    if (p->name.tex) { panel_quad(&p->name, (W - p->name.w) * 0.5f, y, a * 0.92f); y += p->name.h + 0.004f * H; }
    if (p->host.tex) panel_quad(&p->host, (W - p->host.w) * 0.5f, y, a * 0.80f);
    if (p->n < 1) return;
    /* columns along the bottom, tops aligned */
    float cw = W * 0.158f;
    if (cw * p->n > W * 0.94f) cw = W * 0.94f / p->n;
    float gap1 = 0.013f * H, gap2 = 0.0035f * H, maxh = 0;
    for (int i = 0; i < p->n; i++) {
        const pentry_t *e = &p->e[i];
        float h = (e->glyph.h) + gap1 + e->title.h + gap2 + e->d1.h + (e->d2.tex ? gap2 + e->d2.h : 0);
        if (h > maxh) maxh = h;
    }
    float x0 = (W - cw * p->n) * 0.5f, top = H * 0.962f - maxh;
    for (int i = 0; i < p->n; i++) {
        const pentry_t *e = &p->e[i];
        float cx = x0 + cw * (i + 0.5f), yy = top;
        panel_quad(&e->glyph, cx - e->glyph.w * 0.5f, yy, a * 0.85f); yy += e->glyph.h + gap1;
        panel_quad(&e->title, cx - e->title.w * 0.5f, yy, a * 0.95f); yy += e->title.h + gap2;
        panel_quad(&e->d1, cx - e->d1.w * 0.5f, yy, a * 0.85f); yy += e->d1.h + gap2;
        panel_quad(&e->d2, cx - e->d2.w * 0.5f, yy, a * 0.75f);
    }
}

/* ------------------------------------------------------------------ */
/* shooting stars                                                     */
/* ------------------------------------------------------------------ */
typedef struct { int active; float x, y, dx, dy, speed, len, life, age, width; } streak_t;
#define MAXSTREAK 3
static streak_t streaks[MAXSTREAK];

static void streak_spawn(float W, float H, float high) {
    for (int i = 0; i < MAXSTREAK; i++) {
        if (streaks[i].active) continue;
        streak_t *s = &streaks[i];
        float ang = (0.12f + 0.55f * rndf()) * PI_F * 0.5f + (rndf() < 0.5f ? 0 : PI_F * 0.5f - 0.0f);
        /* travel mostly downward, left or right */
        float sgn = rndf() < 0.5f ? 1.f : -1.f;
        float a = (0.18f + 0.42f * rndf());       /* 10-34 degrees from horizontal-ish */
        s->dx = sgn * cosf(a); s->dy = sinf(a);
        (void)ang;
        s->x = (sgn > 0 ? 0.05f + 0.55f * rndf() : 0.4f + 0.55f * rndf()) * W;
        s->y = (0.04f + 0.5f * rndf()) * H;
        s->speed = (0.55f + 0.35f * rndf() + 0.2f * high) * W;
        s->len = (0.12f + 0.10f * rndf()) * W;
        s->life = 0.9f + 0.6f * rndf(); s->age = 0;
        s->width = (1.4f + 0.6f * rndf()) * (H / 1050.f) + 0.5f;
        s->active = 1;
        return;
    }
}

/* ------------------------------------------------------------------ */
/* main                                                               */
/* ------------------------------------------------------------------ */

/* Pick the DRM card that owns a connected connector (Pi 5: card0 may be v3d render-only,
 * card1 the vc4 display controller; numbering can vary). Uses sysfs only. */
static void pick_drm_card(void) {
    if (getenv("SDL_KMSDRM_DEVICE_INDEX")) return;
    const char *vd = getenv("SDL_VIDEODRIVER");
    if (!vd || strcmp(vd, "kmsdrm")) return;
    DIR *d = opendir("/sys/class/drm");
    if (!d) return;
    struct dirent *e; int best = -1;
    while ((e = readdir(d))) {
        int n;
        if (sscanf(e->d_name, "card%d-%*s", &n) != 1 || !strchr(e->d_name, '-')) continue;
        char p[512], st[32] = "";
        snprintf(p, sizeof p, "/sys/class/drm/%.200s/status", e->d_name);
        FILE *f = fopen(p, "r");
        if (!f) continue;
        if (fgets(st, sizeof st, f) && !strncmp(st, "connected", 9) && (best < 0 || n < best)) best = n;
        fclose(f);
    }
    closedir(d);
    if (best >= 0) {
        char v[16]; snprintf(v, sizeof v, "%d", best);
        setenv("SDL_KMSDRM_DEVICE_INDEX", v, 0);
        printf("orb: using DRM card%d (connected connector)\n", best);
    }
}

static void usage(void) {
    fprintf(stderr, "usage: piplayer-orb [--windowed WxH] [--snapshot out.png --frames N] [--fake-audio [LEVEL|song]]\n"
                    "                    [--no-audio] [--nowplaying-dir DIR] [--scale S] [--overlay]\n"
                    "                    [--record DIR [--fps N] [--seconds S]]\n");
}

static int write_snapshot(const char *path, int W, int H) {
    uint8_t *px = malloc((size_t)W * H * 4);
    if (!px) return 0;
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, px);
    uint8_t *fl = malloc((size_t)W * H * 4);
    if (!fl) { free(px); return 0; }
    for (int y = 0; y < H; y++) memcpy(fl + (size_t)y * W * 4, px + (size_t)(H - 1 - y) * W * 4, (size_t)W * 4);
    SDL_Surface *s = SDL_CreateRGBSurfaceWithFormatFrom(fl, W, H, 32, W * 4, SDL_PIXELFORMAT_RGBA32);
    int ok = s && IMG_SavePNG(s, path) == 0;
    if (s) SDL_FreeSurface(s);
    free(fl); free(px);
    return ok;
}

int main(int argc, char **argv) {
    O.ww = 1280; O.wh = 800; O.fake_level = 1.f; O.frames = 120; O.fps = 30; O.seconds = 8.f;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--windowed") && i + 1 < argc) {
            O.windowed = 1;
            if (sscanf(argv[++i], "%dx%d", &O.ww, &O.wh) != 2 || O.ww < 160 || O.wh < 120 || O.ww > 8192 || O.wh > 8192) { usage(); return 2; }
        } else if (!strcmp(argv[i], "--snapshot") && i + 1 < argc) O.snapshot = argv[++i];
        else if (!strcmp(argv[i], "--frames") && i + 1 < argc) O.frames = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--fake-audio")) {
            O.fake_audio = 1;
            if (i + 1 < argc && !strcmp(argv[i + 1], "song")) { O.fake_song = 1; i++; }
            else if (i + 1 < argc && argv[i + 1][0] != '-') O.fake_level = clampf(strtof(argv[++i], NULL), 0.f, 1.f);
        } else if (!strcmp(argv[i], "--no-audio")) O.no_audio = 1;
        else if (!strcmp(argv[i], "--overlay")) O.overlay = 1;
        else if (!strcmp(argv[i], "--record") && i + 1 < argc) O.record = argv[++i];
        else if (!strcmp(argv[i], "--fps") && i + 1 < argc) O.fps = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--seconds") && i + 1 < argc) O.seconds = strtof(argv[++i], NULL);
        else if (!strcmp(argv[i], "--nowplaying-dir") && i + 1 < argc) O.np_dir = argv[++i];
        else if (!strcmp(argv[i], "--scale") && i + 1 < argc) O.fixed_scale = clampf(strtof(argv[++i], NULL), 0.2f, 1.f);
        else { usage(); return 2; }
    }
    if (O.frames < 1) O.frames = 1;
    int rec = O.record != NULL, snap = O.snapshot != NULL || rec;
    int rec_skip = 0;
    if (rec) {
        if (O.snapshot || O.fps < 1 || O.fps > 120 || O.seconds < 0.1f || O.seconds > 600.f) { usage(); return 2; }
        if (mkdir(O.record, 0755) != 0 && errno != EEXIST) { fprintf(stderr, "orb: cannot create %s\n", O.record); return 2; }
        if (!O.fake_audio) O.fake_audio = O.fake_song = 1;   /* default: the scripted song */
        rec_skip = 2 * O.fps;                          /* 2 s warm-up so frame 0 is a settled scene */
        O.frames = rec_skip + (int)(O.seconds * O.fps + 0.5f);
    }
    if (snap) {
        setenv("SDL_VIDEODRIVER", "offscreen", 0);
        O.windowed = 1; rng_state = 0x1234567u;
        if (!O.fixed_scale) O.fixed_scale = 1.f;
        if (O.ww == 1280 && O.wh == 800) { O.ww = 1680; O.wh = 1050; }
    }

    struct sigaction sa; memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_signal; sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL); sigaction(SIGINT, &sa, NULL); sigaction(SIGHUP, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);
    setvbuf(stdout, NULL, _IOLBF, 0);
    fft_init();

    pick_drm_card();
    SDL_SetHint(SDL_HINT_VIDEO_ALLOW_SCREENSAVER, "0");
    SDL_SetHint("SDL_APP_ID", "piplayer-orb");   /* Wayland app_id: the browser session matches its window rule on it */
    if (SDL_Init(SDL_INIT_VIDEO | SDL_INIT_TIMER) != 0) {
        fprintf(stderr, "orb: SDL_Init failed: %s\n", SDL_GetError());
        return 1;
    }
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, SDL_GL_CONTEXT_PROFILE_ES);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 2);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 0);
    SDL_GL_SetAttribute(SDL_GL_DOUBLEBUFFER, 1);
    SDL_GL_SetAttribute(SDL_GL_RED_SIZE, 8); SDL_GL_SetAttribute(SDL_GL_GREEN_SIZE, 8);
    SDL_GL_SetAttribute(SDL_GL_BLUE_SIZE, 8);

    Uint32 wflags = SDL_WINDOW_OPENGL | SDL_WINDOW_SHOWN;
    int cw = 0, ch = 0;
    if (!O.windowed) {
        wflags |= SDL_WINDOW_FULLSCREEN_DESKTOP;
        /* KMSDRM sizes the window itself; a Wayland compositor wants a non-zero nominal size */
        const char *drv = SDL_GetCurrentVideoDriver();
        if (drv && strcmp(drv, "kmsdrm") != 0) { cw = 1280; ch = 720; }
    }
    else { cw = O.ww; ch = O.wh; }
    SDL_Window *win = SDL_CreateWindow("piplayer-orb", SDL_WINDOWPOS_UNDEFINED, SDL_WINDOWPOS_UNDEFINED, cw, ch, wflags);
    if (!win && !O.windowed) {   /* some drivers (Wayland) want a nominal size even for fullscreen-desktop */
        win = SDL_CreateWindow("piplayer-orb", SDL_WINDOWPOS_UNDEFINED, SDL_WINDOWPOS_UNDEFINED, 1280, 720, wflags);
    }
    if (!win) { fprintf(stderr, "orb: window failed: %s\n", SDL_GetError()); SDL_Quit(); return 1; }
    SDL_GLContext ctx = SDL_GL_CreateContext(win);
    if (!ctx) { fprintf(stderr, "orb: GL context failed: %s\n", SDL_GetError()); SDL_DestroyWindow(win); SDL_Quit(); return 1; }
    SDL_ShowCursor(SDL_DISABLE);
    int vsync_ok = !snap && SDL_GL_SetSwapInterval(1) == 0;
    if (!snap && !vsync_ok) fprintf(stderr, "orb: vsync unavailable, falling back to timed loop\n");

    int W = 0, H = 0;
    int compositor = !snap && strcmp(SDL_GetCurrentVideoDriver(), "kmsdrm") != 0 && strcmp(SDL_GetCurrentVideoDriver(), "offscreen") != 0;
    if (compositor) {   /* Wayland/X11: wait (bounded) for the compositor to settle the fullscreen size */
        int lw = -1, lh = -1, stable = 0;
        for (int i = 0; i < 60 && stable < 6; i++) {
            SDL_PumpEvents();
            int tw, th; SDL_GL_GetDrawableSize(win, &tw, &th);
            if (tw == lw && th == lh) stable++; else { stable = 0; lw = tw; lh = th; }
            SDL_Delay(10);
        }
    }
    SDL_GL_GetDrawableSize(win, &W, &H);
    if (W < 16 || H < 16) { fprintf(stderr, "orb: bad drawable size %dx%d\n", W, H); return 1; }
    float refresh = 60.f;
    SDL_DisplayMode dm;
    if (SDL_GetWindowDisplayMode(win, &dm) == 0 && dm.refresh_rate > 20 && dm.refresh_rate < 250) refresh = (float)dm.refresh_rate;
    printf("orb: %dx%d @%.0fHz driver=%s GL=%s\n", W, H, refresh, SDL_GetCurrentVideoDriver(), (const char *)glGetString(GL_RENDERER));

    if (!gl_init()) { fprintf(stderr, "orb: GL init failed\n"); return 1; }

    if (TTF_Init() != 0) fprintf(stderr, "orb: TTF_Init: %s\n", TTF_GetError());
    else fonts_open(H);
    IMG_Init(IMG_INIT_JPG | IMG_INIT_PNG);

    float scale = O.fixed_scale > 0 ? O.fixed_scale : 0.70f;
    const float SC_MIN = 0.35f, SC_MAX = 1.0f;
    float R_px = 0.30f * H;
    float box_px = 3.0f * R_px;
    #define SIDE_FOR(s) (((int)(box_px * (s)) + 7) & ~7)
    if (!fbo_resize(SIDE_FOR(scale))) return 1;

    /* state */
    double t0 = now_sec(), tprev = t0, tsim = 0;
    double phase = 0;          /* swirl clock */
    float twist_phase = 0;
    float breath_phase = 0;
    float dim = 1.f, dim_tgt = 1.f;
    float cy_frac = 0.5f;
    sel_t cur = {0}, shown = {0};
    double np_next = 0;
    float ov_a = 0, ov_tgt = 0;
    double ov_changed = -1000;
    tex_t t_title = {0}, t_artist = {0}, t_art = {0};
    int paused_now = 0;
    char hint_name[128], hint_code[40] = "", hint_net[160] = "";
    device_name(hint_name, sizeof hint_name);
    panel_t panel; memset(&panel, 0, sizeof panel);
    unsigned hint_mask = 0;
    double net_next = 0;
    float hint_a = 0;
    tex_t t_ret = {0, 0, 0};          /* overlay: "press any key to return" */
    double ov_input_px = 0;           /* overlay: accumulated pointer travel */
    /* seconds before input closes the overlay (default 0.8). The "Orb" button sets more: the hand that
       just clicked it is still moving away from the mouse button. */
    double ov_grace = 0.8;
    { const char *g = getenv("PIPLAYER_OVERLAY_GRACE"); if (g && atof(g) > 0 && atof(g) < 10) ov_grace = atof(g); }
    int first_w = W, first_h = H;
    double idle_since = t0;   /* idle-hint clock starts now: the panel fades in ~5 s after launch */
    float streak_timer = snap ? 0.4f : 1.5f;
    double up_wait = 10, last_adj = tsim;
    double frame_acc = 0; int frame_n = 0;
    double avg_hist[45]; int hi = 0, hn = 0;
    double log_next = t0 + 60, log_frames_t = t0; int log_frames = 0;
    double seed_t = 0;
    int frame = 0;
    int exit_code = 0;
    float period_ms = 1000.f / refresh;
    (void)frame_acc; (void)frame_n;

    for (; !g_quit; frame++) {
        double now = now_sec();
        float dt;
        if (snap) { dt = rec ? 1.f / O.fps : 1.f / 60.f; tsim += dt; now = t0 + tsim; }
        else { dt = clampf((float)(now - tprev), 0.0005f, 0.1f); tsim = now - t0; }
        tprev = now;

        SDL_Event ev;
        while (SDL_PollEvent(&ev)) {
            if (ev.type == SDL_QUIT) g_quit = 1;
            if (O.overlay && !snap && now - t0 > ov_grace) {   /* screensaver mode: any real input closes it */
                if (ev.type == SDL_KEYDOWN || ev.type == SDL_MOUSEBUTTONDOWN || ev.type == SDL_MOUSEWHEEL || ev.type == SDL_FINGERDOWN) g_quit = 1;
                if (ev.type == SDL_MOUSEMOTION) { ov_input_px += abs(ev.motion.xrel) + abs(ev.motion.yrel); if (ov_input_px > 10) g_quit = 1; }
            }
            if (compositor && ev.type == SDL_WINDOWEVENT && ev.window.event == SDL_WINDOWEVENT_SIZE_CHANGED) {
                int tw, th; SDL_GL_GetDrawableSize(win, &tw, &th);
                /* layout is sized once; a changed output means "start over" (the supervisor restarts us) */
                if (tw != first_w || th != first_h) { printf("orb: output size changed to %dx%d, exiting\n", tw, th); g_quit = 1; }
            }
            if (O.windowed && !snap && ev.type == SDL_KEYDOWN && (ev.key.keysym.sym == SDLK_ESCAPE || ev.key.keysym.sym == SDLK_q)) g_quit = 1;
        }

        /* audio */
        if (!O.fake_audio && !O.no_audio) audio_pump(&A, now);
        analyze(&A, dt, now, tsim);
        float bass = A.env[0], mid = A.env[1], high = A.env[2], energy = A.env[3];

        /* now playing */
        if (now >= np_next) {
            np_poll(&cur);
            code_poll(hint_code, sizeof hint_code);
            hint_mask = O.overlay ? 0 : sources_detect();
            if (now >= net_next) { net_line(hint_net, sizeof hint_net); net_next = now + 5.0; }
            np_next = now + 1.0;
        }
        if (cur.valid && (!shown.valid || strcmp(cur.key, shown.key) != 0)) {
            /* track changed: fade out, then swap */
            ov_tgt = 0;
            if (ov_a < 0.03f || !shown.valid) {
                tex_free(&t_title); tex_free(&t_artist); tex_free(&t_art);
                shown = cur;
                int maxw = (int)(W * 0.46f);
                SDL_Color c1 = {236, 242, 255, 255}, c2 = {150, 165, 205, 255};
                if (have_fonts) {
                    t_title = render_line(shown.np.title[0] ? shown.np.title : "Unknown title", f_title, f_title_cjk, maxw, c1);
                    t_artist = render_line(shown.np.artist, f_artist, f_artist_cjk, maxw, c2);
                    if (shown.np.art[0]) t_art = load_art(shown.np.art, 192);
                }
                ov_changed = now;
            }
        } else if (!cur.valid) {
            ov_tgt = 0;
            if (ov_a < 0.03f && shown.valid) {
                tex_free(&t_title); tex_free(&t_artist); tex_free(&t_art);
                memset(&shown, 0, sizeof shown);
            }
        }
        if (cur.valid && shown.valid && !strcmp(cur.key, shown.key)) {
            paused_now = cur.valid == 2;
            float base = (now - ov_changed < 10.0) ? 1.f : 0.62f;
            ov_tgt = base * (paused_now ? 0.6f : 1.f);
        }
        ov_a += (ov_tgt - ov_a) * (1.f - expf(-dt * (ov_tgt > ov_a ? 2.2f : 4.0f)));
        dim_tgt = shown.valid && paused_now ? 0.55f : 1.f;
        dim += (dim_tgt - dim) * (1.f - expf(-dt * 1.5f));
        cy_frac += ((shown.valid ? 0.445f : (hint_a > 0.05f ? 0.475f : 0.5f)) - cy_frac) * (1.f - expf(-dt * 1.2f));

        /* animation clocks: continuous, speed modulated by audio */
        float speed = 1.0f + 0.9f * energy + 0.5f * mid;
        phase += dt * speed;
        twist_phase += dt * (0.07f + 0.05f * mid);
        breath_phase += dt * 0.55f;
        float twist = 0.85f * sinf(twist_phase) + 0.35f * sinf(twist_phase * 2.3f + 1.f);
        float breath = 0.5f + 0.5f * sinf(breath_phase);
        float idle = 1.f - clampf(energy * 3.f, 0.f, 1.f);
        float breath_eff = breath * (0.6f + 0.4f * idle);

        /* ---- pass 1: nebula into FBO ---- */
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        glViewport(0, 0, fbo_side, fbo_side);
        glDisable(GL_BLEND);
        glUseProgram(P_neb.prog);
        bind_quad();
        glUniform4f(P_neb.u[0], 0, 0, 1, 1); glUniform2f(P_neb.u[1], 1, 1); glUniform1f(P_neb.u[2], 0);
        /* quad covers clip space: use identity mapping via rect/res trick */
        glUniform4f(P_neb.u[0], 0, 0, (float)fbo_side, (float)fbo_side);
        glUniform2f(P_neb.u[1], (float)fbo_side, (float)fbo_side);
        glUniform2f(P_neb.u[3], (float)fbo_side, (float)fbo_side);
        glUniform1f(P_neb.u[4], (float)fmod(phase, 100000.0));
        glUniform1f(P_neb.u[5], bass); glUniform1f(P_neb.u[6], mid); glUniform1f(P_neb.u[7], high);
        glUniform1f(P_neb.u[8], energy); glUniform1f(P_neb.u[9], dim);
        glUniform1f(P_neb.u[10], twist); glUniform1f(P_neb.u[11], breath_eff);
        draw_quad();

        /* ---- pass 2: screen ---- */
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glViewport(0, 0, W, H);
        glClearColor(0, 0, 0, 1);
        glClear(GL_COLOR_BUFFER_BIT);
        glEnable(GL_BLEND);
        glBlendFunc(GL_ONE, GL_ONE);

        /* stars */
        glUseProgram(P_star.prog);
        glBindBuffer(GL_ARRAY_BUFFER, vbo_star);
        glEnableVertexAttribArray(0); glEnableVertexAttribArray(1);
        glVertexAttribPointer(0, 4, GL_FLOAT, GL_FALSE, 20, (void *)0);
        glVertexAttribPointer(1, 1, GL_FLOAT, GL_FALSE, 20, (void *)16);
        glUniform1f(P_star.u[0], (float)fmod(tsim, 3600.0)); glUniform1f(P_star.u[1], high);
        glUniform1f(P_star.u[2], dim); glUniform1f(P_star.u[3], H / 1050.f > 0.6f ? H / 1050.f : 0.6f);
        glDrawArrays(GL_POINTS, 0, NSTARS);
        glDisableVertexAttribArray(1);

        /* nebula blit */
        glUseProgram(P_blit.prog);
        bind_quad();
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, fbo_tex);
        glUniform1i(P_blit.u[3], 0);
        glUniform2f(P_blit.u[1], (float)W, (float)H);
        glUniform4f(P_blit.u[0], W * 0.5f - box_px * 0.5f, H * cy_frac - box_px * 0.5f, box_px, box_px);
        glUniform1f(P_blit.u[2], 1.f);
        seed_t = fmod(seed_t + 0.0137, 1.0);
        glUniform1f(P_blit.u[4], (float)seed_t);
        draw_quad();

        /* shooting stars */
        streak_timer -= dt;
        if (streak_timer <= 0) {
            streak_spawn((float)W, (float)H, high);
            streak_timer = 3.f + 3.f * rndf() - 1.0f * high;
            if (rndf() < 0.15f) streak_timer = 0.4f; /* occasional pair */
        }
        glUseProgram(P_streak.prog);
        bind_quad();
        glUniform2f(P_streak.u[2], (float)W, (float)H);
        for (int i = 0; i < MAXSTREAK; i++) {
            streak_t *s = &streaks[i];
            if (!s->active) continue;
            s->age += dt;
            if (s->age >= s->life) { s->active = 0; continue; }
            float k = s->age / s->life;
            float hx = s->x + s->dx * s->speed * s->age, hy = s->y + s->dy * s->speed * s->age;
            float a = sinf(PI_F * clampf(k * 1.15f, 0.f, 1.f));
            glUniform2f(P_streak.u[0], hx, hy); glUniform2f(P_streak.u[1], s->dx, s->dy);
            glUniform1f(P_streak.u[3], s->len * (0.4f + 0.6f * a)); glUniform1f(P_streak.u[4], s->width);
            glUniform1f(P_streak.u[5], a * dim);
            draw_quad();
        }

        /* overlay */
        if (ov_a > 0.004f && (t_title.tex || t_artist.tex || t_art.tex)) {
            glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
            glUseProgram(P_tex.prog);
            bind_quad();
            glActiveTexture(GL_TEXTURE0);
            glUniform1i(P_tex.u[3], 0);
            glUniform2f(P_tex.u[1], (float)W, (float)H);
            glUniform1f(P_tex.u[2], 0.f);
            float artpx = t_art.tex ? 0.088f * H : 0.f, gap = 0.018f * H;
            int tw = t_title.w > t_artist.w ? t_title.w : t_artist.w;
            float lh1 = (float)t_title.h, lh2 = (float)t_artist.h;
            float block_h = lh1 + (t_artist.tex ? lh2 + 0.004f * H : 0.f);
            float row_h = block_h > artpx ? block_h : artpx;
            float total_w = artpx + (artpx > 0 && tw > 0 ? gap : 0) + tw;
            float x0 = floorf((W - total_w) * 0.5f);
            float y0 = floorf(H * 0.885f);
            float rise = (1.f - ov_a) * 6.f;
            if (t_art.tex) {
                glBindTexture(GL_TEXTURE_2D, t_art.tex);
                glUniform4f(P_tex.u[0], x0, y0 + (row_h - artpx) * 0.5f + rise, artpx, artpx);
                glUniform1f(P_tex.u[4], ov_a); glUniform1f(P_tex.u[5], 0.012f * H);
                glUniform2f(P_tex.u[6], artpx, artpx);
                draw_quad();
            }
            float tx = x0 + (artpx > 0 ? artpx + gap : 0);
            float ty = y0 + (row_h - block_h) * 0.5f + rise;
            glUniform1f(P_tex.u[5], 0.f);
            if (t_title.tex) {
                glBindTexture(GL_TEXTURE_2D, t_title.tex);
                float cx = artpx > 0 ? tx : x0 + (total_w - t_title.w) * 0.5f;
                glUniform4f(P_tex.u[0], floorf(cx), floorf(ty), (float)t_title.w, (float)t_title.h);
                glUniform1f(P_tex.u[4], ov_a);
                draw_quad();
            }
            if (t_artist.tex) {
                glBindTexture(GL_TEXTURE_2D, t_artist.tex);
                float cx = artpx > 0 ? tx : x0 + (total_w - t_artist.w) * 0.5f;
                glUniform4f(P_tex.u[0], floorf(cx), floorf(ty + lh1 + 0.004f * H), (float)t_artist.w, (float)t_artist.h);
                glUniform1f(P_tex.u[4], ov_a * 0.9f);
                draw_quad();
            }
        }
        /* idle panel: device name + every way to connect (see panel_build) */
        {
            int idle = !cur.valid && !shown.valid;
            if (!idle) idle_since = now;
            float htgt = (idle && now - idle_since > 5.0 && have_fonts && !O.overlay) ? 1.f : 0.f;
            hint_a += (htgt - hint_a) * (1.f - expf(-dt * (htgt > hint_a ? 0.7f : 6.0f)));
            if (hint_a > 0.004f) {
                panel_build(&panel, hint_mask, hint_name, hint_code, hint_net, W, H);
                panel_draw(&panel, W, H, hint_a);
            }
            if (O.overlay && have_fonts) {
                if (!t_ret.tex) {
                    SDL_Color c = {150, 165, 205, 255};
                    t_ret = render_line("Press any key to return", f_artist, NULL, (int)(W * 0.8f), c);
                }
                float k = (float)tsim;
                float a = clampf((k - 1.0f) / 0.8f, 0.f, 1.f) * (1.f - clampf((k - 6.0f) / 1.5f, 0.f, 1.f));
                if (a > 0.004f && t_ret.tex) {
                    glEnable(GL_BLEND);
                    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
                    glUseProgram(P_tex.prog);
                    bind_quad();
                    glActiveTexture(GL_TEXTURE0);
                    glUniform1i(P_tex.u[3], 0);
                    glUniform2f(P_tex.u[1], (float)W, (float)H);
                    glUniform1f(P_tex.u[2], 0.f); glUniform1f(P_tex.u[5], 0.f);
                    /* top of the screen: the now-playing row sits at the bottom (y0 = 0.885 H) */
                    panel_quad(&t_ret, (W - t_ret.w) * 0.5f, H * 0.045f, a * 0.8f);
                }
            }
        }
        glDisable(GL_BLEND);

        if (snap) {
            glFinish();
            if (rec) {
                if (frame >= rec_skip) {
                    char fn[1100]; snprintf(fn, sizeof fn, "%s/frame_%05d.png", O.record, frame - rec_skip);
                    if (!write_snapshot(fn, W, H)) { fprintf(stderr, "orb: frame write failed\n"); exit_code = 3; break; }
                }
                if (frame + 1 >= O.frames) { printf("orb: recorded %d frames to %s\n", frame + 1 - rec_skip, O.record); break; }
                continue;
            }
            if (frame + 1 >= O.frames) {
                double a = now_sec();
                if (!write_snapshot(O.snapshot, W, H)) { fprintf(stderr, "orb: snapshot write failed\n"); exit_code = 3; }
                else printf("orb: wrote %s\n", O.snapshot);
                (void)a;
                break;
            }
            if (frame == 0) log_frames_t = now_sec();
            continue;
        }

        SDL_GL_SwapWindow(win);
        if (!vsync_ok) { double el = now_sec() - now; if (el < 1.0 / refresh) usleep((useconds_t)((1.0 / refresh - el) * 1e6)); }

        /* adaptive scale */
        double done = now_sec();
        double ft = (done - now) * 1000.0;  /* ms for whole frame incl. vsync wait */
        avg_hist[hi] = ft; hi = (hi + 1) % 45; if (hn < 45) hn++;
        log_frames++;
        if (!O.fixed_scale && hn == 45 && frame > 120) {
            double s = 0; for (int i = 0; i < 45; i++) s += avg_hist[i];
            s /= 45;
            if (s > period_ms * 1.22 && tsim - last_adj > 1.0 && scale > SC_MIN) {
                scale = clampf(scale - 0.05f, SC_MIN, SC_MAX);
                if (fbo_resize(SIDE_FOR(scale))) printf("orb: scale down -> %.2f (avg %.1fms)\n", scale, s);
                up_wait = up_wait * 2 > 240 ? 240 : up_wait * 2; last_adj = tsim; hn = 0; hi = 0;
            } else if (s < period_ms * 1.08 && tsim - last_adj > up_wait && scale < SC_MAX) {
                scale = clampf(scale + 0.05f, SC_MIN, SC_MAX);
                if (fbo_resize(SIDE_FOR(scale))) printf("orb: scale up -> %.2f\n", scale);
                last_adj = tsim; hn = 0; hi = 0;
            }
        }
        if (now >= log_next) {
            double el = done - log_frames_t;
            printf("orb: fps=%.1f scale=%.2f audio=%s b/m/h=%.2f/%.2f/%.2f track=%s\n", log_frames / (el > 0 ? el : 1), scale,
                   O.fake_audio ? "fake" : (A.have_audio ? "on" : "idle"), A.env[0], A.env[1], A.env[2], shown.valid ? "yes" : "no");
            log_frames = 0; log_frames_t = done; log_next = now + 60;
        }
    }

    audio_stop(&A);
    tex_free(&t_title); tex_free(&t_artist); tex_free(&t_art); tex_free(&t_ret); panel_free(&panel);
    if (f_title) TTF_CloseFont(f_title);
    if (f_artist) TTF_CloseFont(f_artist);
    if (f_title_cjk) TTF_CloseFont(f_title_cjk);
    if (f_artist_cjk) TTF_CloseFont(f_artist_cjk);
    if (f_small) TTF_CloseFont(f_small);
    if (f_name) TTF_CloseFont(f_name);
    if (f_label) TTF_CloseFont(f_label);
    if (TTF_WasInit()) TTF_Quit();
    IMG_Quit();
    SDL_GL_DeleteContext(ctx);
    SDL_DestroyWindow(win);
    SDL_Quit();
    return exit_code;
}
