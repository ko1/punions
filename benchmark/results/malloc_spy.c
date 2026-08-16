// LD_PRELOAD malloc spy: log big allocations/frees with return stacks.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <execinfo.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <unistd.h>

static void *(*real_malloc)(size_t) = NULL;
static void (*real_free)(void *) = NULL;
static void *(*real_calloc)(size_t, size_t) = NULL;
static void *(*real_realloc)(void *, size_t) = NULL;
static FILE *out = NULL;
static size_t threshold = 65536;
static __thread int busy = 0;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;

static void init(void) {
    if (real_malloc) return;
    real_malloc = dlsym(RTLD_NEXT, "malloc");
    real_free = dlsym(RTLD_NEXT, "free");
    real_calloc = dlsym(RTLD_NEXT, "calloc");
    real_realloc = dlsym(RTLD_NEXT, "realloc");
    const char *p = getenv("MSPY_OUT");
    const char *t = getenv("MSPY_MIN");
    if (t) threshold = strtoul(t, NULL, 10);
    if (p && !out) out = fopen(p, "w");
}

static void log_ev(const char *ev, void *ptr, size_t sz) {
    if (!out || busy) return;
    busy = 1;
    void *bt[12];
    int n = backtrace(bt, 12);
    pthread_mutex_lock(&mu);
    fprintf(out, "%s %p %zu", ev, ptr, sz);
    for (int i = 2; i < n; i++) fprintf(out, " %p", bt[i]);
    fputc('\n', out);
    pthread_mutex_unlock(&mu);
    busy = 0;
}

void *malloc(size_t sz) {
    init();
    void *p = real_malloc(sz);
    if (sz >= threshold) log_ev("M", p, sz);
    return p;
}
void *calloc(size_t n, size_t sz) {
    if (!real_calloc) { // dlsym 中の calloc は静的バッファで逃がす
        static char boot[8192]; static size_t used = 0;
        size_t need = n * sz;
        if (used + need > sizeof(boot)) return NULL;
        void *p = boot + used; used += (need + 15) & ~15UL;
        return p;
    }
    void *p = real_calloc(n, sz);
    if (n * sz >= threshold) log_ev("C", p, n * sz);
    return p;
}
void *realloc(void *old, size_t sz) {
    init();
    void *p = real_realloc(old, sz);
    if (sz >= threshold) log_ev("R", p, sz);
    return p;
}
void free(void *p) {
    init();
    // 大 alloc の対応 free 突合はポインタ一致で行う(サイズ不明のため全 free を出すと重い)
    if (p && out) {
        // malloc_usable_size で大物のみ記録
        extern size_t malloc_usable_size(void *);
        size_t us = malloc_usable_size(p);
        if (us >= threshold) log_ev("F", p, us);
    }
    real_free(p);
}
