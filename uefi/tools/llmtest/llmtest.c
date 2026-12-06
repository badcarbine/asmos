/*
 * llmtest - run AsmOS's assembly inference engine (programs/llm.inc) on
 * Linux, to test it against a reference.
 *
 *   llmtest MODEL.gguf info
 *   llmtest MODEL.gguf tok "text"            token ids
 *   llmtest MODEL.gguf eval 1,2,3 [OUT]       evaluate tokens; top 5 at each
 *                                             step; OUT.logits / OUT.hidden =
 *                                             last logits / per-layer outputs
 *   llmtest MODEL.gguf chat "question" [N]    chat template + up to N tokens
 *
 * Environment: THREADS (default: all processors), CTX (default 4096),
 * TEMP (default 0 = greedy).
 * Build: see build.sh.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define MSABI __attribute__((ms_abi))
extern int64_t MSABI llm_open(const void *base, uint64_t size, uint32_t n_ctx);
extern int64_t MSABI llm_setup(void *work, uint32_t n_threads);
extern void MSABI llm_worker(uint32_t index);
extern int64_t MSABI llm_close_workers(void);
extern void MSABI llm_stop(void);
extern int64_t MSABI llm_tokenize(const char *text, uint64_t len, int32_t *out, uint32_t max);
extern float *MSABI llm_eval(uint32_t token, uint32_t pos);
extern int64_t MSABI llm_sample(float *logits, uint32_t n_pos, const void *params);
extern int64_t MSABI llm_token_str(uint32_t id, char *out);
extern int64_t MSABI llm_token_id(const char *s, uint64_t len);
extern int64_t MSABI llm_is_eog(uint32_t id);
extern int64_t MSABI llm_get(uint32_t which);
extern const char *MSABI llm_errstr(int32_t code);
extern void MSABI llm_seed(uint64_t s);
extern void MSABI llm_debug(float *buf);

struct sparams { float temp, top_p, rep_pen; uint32_t top_k, rep_last; };

static void *worker(void *arg) { llm_worker((uint32_t)(uintptr_t)arg); return NULL; }

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

static void top5(const float *l, int n) {
    int id[5]; float v[5];
    for (int k = 0; k < 5; k++) { id[k] = -1; v[k] = -1e30f; }
    for (int i = 0; i < n; i++) {
        if (l[i] <= v[4]) continue;
        int k = 4;
        while (k > 0 && l[i] > v[k - 1]) { v[k] = v[k - 1]; id[k] = id[k - 1]; k--; }
        v[k] = l[i]; id[k] = i;
    }
    char s[512];
    for (int k = 0; k < 5; k++) {
        int len = (int)llm_token_str(id[k], s);
        s[len] = 0;
        printf("  %6d %8.3f %-14s", id[k], v[k], s);
    }
    printf("\n");
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: llmtest MODEL info|tok|eval|chat ...\n"); return 1; }
    int fd = open(argv[1], O_RDONLY);
    if (fd < 0) { perror(argv[1]); return 1; }
    struct stat st;
    fstat(fd, &st);
    void *base = mmap(NULL, st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (base == MAP_FAILED) { perror("mmap"); return 1; }
    madvise(base, st.st_size, MADV_RANDOM);
    uint32_t ctx = getenv("CTX") ? atoi(getenv("CTX")) : 4096;
    double t0 = now();
    int64_t need = llm_open(base, st.st_size, ctx);
    if (need < 0) { fprintf(stderr, "llm_open: %s\n", llm_errstr((int)need)); return 1; }
    void *work;
    if (posix_memalign(&work, 4096, need)) { fprintf(stderr, "no memory\n"); return 1; }
    int nt = getenv("THREADS") ? atoi(getenv("THREADS")) : (int)sysconf(_SC_NPROCESSORS_ONLN);
    if (llm_setup(work, nt)) { fprintf(stderr, "llm_setup failed\n"); return 1; }
    for (int i = 1; i < nt; i++) {
        pthread_t th;
        pthread_create(&th, NULL, worker, (void *)(uintptr_t)i);
    }
    int64_t nw = llm_close_workers();
    fprintf(stderr, "opened in %.2f s: vocab %ld, layers %ld, arch %ld, experts %ld/%ld, "
            "ctx %ld, work %.1f MB, %ld workers\n", now() - t0, llm_get(0), llm_get(1),
            llm_get(5), llm_get(7), llm_get(6), llm_get(2), need / 1048576.0, nw);

    const char *cmd = argv[2];
    static int32_t toks[65536];
    char s[4096];
    if (!strcmp(cmd, "info")) {
        return 0;
    } else if (!strcmp(cmd, "tok") && argc > 3) {
        int n = (int)llm_tokenize(argv[3], strlen(argv[3]), toks, 65536);
        for (int i = 0; i < n; i++) printf("%d%c", toks[i], i + 1 < n ? ',' : '\n');
    } else if (!strcmp(cmd, "eval") && argc > 3) {
        int n = 0;
        for (char *p = argv[3]; *p; ) {
            toks[n++] = strtol(p, &p, 10);
            if (*p == ',') p++;
        }
        int nl = (int)llm_get(1), ne = (int)llm_get(3), nv = (int)llm_get(0);
        float *hid = calloc((size_t)nl * ne, sizeof(float));
        float *l = NULL;
        for (int i = 0; i < n; i++) {
            llm_debug(i == n - 1 ? hid : NULL);
            double t = now();
            l = llm_eval(toks[i], i);
            if (!l) { fprintf(stderr, "eval failed\n"); return 1; }
            printf("pos %d tok %d (%.2f s):", i, toks[i], now() - t);
            top5(l, nv);
        }
        if (argc > 4) {
            snprintf(s, sizeof s, "%s.logits", argv[4]);
            FILE *f = fopen(s, "wb"); fwrite(l, 4, nv, f); fclose(f);
            snprintf(s, sizeof s, "%s.hidden", argv[4]);
            f = fopen(s, "wb"); fwrite(hid, 4, (size_t)nl * ne, f); fclose(f);
        }
    } else if (!strcmp(cmd, "chat") && argc > 3) {
        int maxgen = argc > 4 ? atoi(argv[4]) : 200;
        snprintf(s, sizeof s, "<|im_start|>user\n%s<|im_end|>\n<|im_start|>assistant\n", argv[3]);
        int n = (int)llm_tokenize(s, strlen(s), toks, 65536);
        struct sparams sp = { getenv("TEMP") ? atof(getenv("TEMP")) : 0.0f, 0.8f, 1.05f, 20, 64 };
        llm_seed((uint64_t)time(NULL));
        double t = now();
        float *l = NULL;
        for (int i = 0; i < n; i++) l = llm_eval(toks[i], i);
        double tp = now() - t;
        fprintf(stderr, "[prompt: %d tokens in %.1f s, %.2f tok/s]\n", n, tp, n / tp);
        int pos = n, gen = 0;
        t = now();
        while (gen < maxgen && pos < (int)llm_get(2)) {
            int tok = (int)llm_sample(l, pos, &sp);
            if (llm_is_eog(tok)) break;
            int len = (int)llm_token_str(tok, s);
            fwrite(s, 1, len, stdout);
            fflush(stdout);
            l = llm_eval(tok, pos++);
            gen++;
        }
        double tg = now() - t;
        fprintf(stderr, "\n[generated %d tokens in %.1f s, %.2f tok/s]\n", gen, tg, gen / tg);
    } else {
        fprintf(stderr, "unknown command\n");
        return 1;
    }
    llm_stop();
    return 0;
}
