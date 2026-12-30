#define _GNU_SOURCE
#include "capture.h"
#include <errno.h>
#include <execinfo.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

extern void *__libc_malloc(size_t);
extern void *__libc_calloc(size_t, size_t);
extern void *__libc_realloc(void *, size_t);
extern void *__libc_memalign(size_t, size_t);
extern void *__libc_valloc(size_t);
extern void *__libc_pvalloc(size_t);

static struct capture *capture;
static unsigned image;
static _Thread_local bool busy;

// An exec'd child can be killed without running any destructors. Save its load
// addresses before recording, and write counts directly into the shared file.
static bool save_maps(int dir, unsigned id) {
    char name[32];
    snprintf(name, sizeof name, "maps-%u", id);
    int in = open("/proc/self/maps", O_RDONLY | O_CLOEXEC);
    if (in < 0)
        return false;
    int out = openat(dir, name, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (out < 0) {
        close(in);
        return false;
    }
    char buf[8192];
    ssize_t n;
    while ((n = read(in, buf, sizeof buf)) > 0)
        if (write(out, buf, n) != n)
            break;
    close(in);
    return close(out) == 0 && n == 0;
}

__attribute__((constructor)) static void start(void) {
    const char *root = getenv("BASELINE_ALLOC_DIR");
    if (!root)
        return;
    int dir = open(root, O_DIRECTORY | O_CLOEXEC);
    int fd = openat(dir, "capture", O_RDWR | O_CLOEXEC);
    struct capture *data = mmap(NULL, sizeof *data, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (data == MAP_FAILED) {
        perror("baseline: cannot open allocation capture");
        _exit(1);
    }
    atomic_fetch_add(&data->writers, 1);
    if (data->scope != STOPPED) {
        image = atomic_fetch_add(&data->images, 1) + 1;
        if (image > IMAGES || !save_maps(dir, image)) {
            data->incomplete = true;
        } else {
            if (getpid() == data->test_pid)
                data->loaded = true;
            capture = data;
        }
    }
    atomic_fetch_sub(&data->writers, 1);
    close(dir);
}

__attribute__((noinline)) static void record(void *ptr, size_t size) {
    if (!capture || busy || !ptr)
        return;
    unsigned scope = capture->scope;
    if (scope == OFF || scope == STOPPED || capture->incomplete)
        return;

    int saved = errno;
    busy = true;
    void *stack[2 + FRAMES] = {0};
    int count = backtrace(stack, 2 + FRAMES);
    unsigned hash = image * 31 + scope;
    for (int i = 2; i < count; ++i)
        hash = hash * 16777619u ^ ((uintptr_t)stack[i] >> 2);

    atomic_fetch_add(&capture->writers, 1);
    if (capture->scope == STOPPED)
        goto done;
    for (unsigned i = 0; i < SITES; ++i) {
        struct site *site = &capture->sites[(hash + i) % SITES];
        unsigned id = atomic_load(&site->image);
        if (!id && atomic_compare_exchange_strong(&site->image, &id, UINT32_MAX)) {
            site->scope = scope;
            memcpy(site->frames, stack + 2, sizeof site->frames);
            atomic_store(&site->image, image);
        } else if (id != image || site->scope != scope ||
                   memcmp(site->frames, stack + 2, sizeof site->frames)) {
            continue;
        }
        atomic_fetch_add(&site->calls, 1);
        if (atomic_fetch_add(&site->bytes, size) > UINT64_MAX - size)
            capture->incomplete = true;
        goto done;
    }
    capture->incomplete = true;
done:
    atomic_fetch_sub(&capture->writers, 1);
    busy = false;
    errno = saved;
}

void *malloc(size_t size) {
    void *ptr = __libc_malloc(size);
    record(ptr, size);
    return ptr;
}

void *calloc(size_t n, size_t size) {
    void *ptr = __libc_calloc(n, size);
    record(ptr, n * size);
    return ptr;
}

void *realloc(void *old, size_t size) {
    void *ptr = __libc_realloc(old, size);
    record(ptr, size);
    return ptr;
}

void *valloc(size_t size) {
    void *ptr = __libc_valloc(size);
    record(ptr, size);
    return ptr;
}

void *pvalloc(size_t size) {
    void *ptr = __libc_pvalloc(size);
    record(ptr, size);
    return ptr;
}

void *memalign(size_t align, size_t size) {
    void *ptr = __libc_memalign(align, size);
    record(ptr, size);
    return ptr;
}

void *aligned_alloc(size_t align, size_t size) {
    if (!align || (align & (align - 1))) {
        errno = EINVAL;
        return NULL;
    }
    void *ptr = __libc_memalign(align, size);
    record(ptr, size);
    return ptr;
}

int posix_memalign(void **out, size_t align, size_t size) {
    if (align < sizeof(void *) || (align & (align - 1)))
        return EINVAL;
    int saved = errno;
    void *ptr = __libc_memalign(align, size);
    errno = saved;
    if (!ptr)
        return ENOMEM;
    *out = ptr;
    record(ptr, size);
    return 0;
}
