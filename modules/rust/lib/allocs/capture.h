#pragma once

#include <stdatomic.h>
#include <stdint.h>
#include <sys/types.h>

#define FRAMES 8
#define SITES (1u << 16)
#define IMAGES 1024

enum scope { OFF, WHOLE, SECTION, STOPPED };

struct site {
    atomic_uint image;
    enum scope scope;
    void *frames[FRAMES];
    atomic_uint_fast64_t calls;
    atomic_uint_fast64_t bytes;
};

struct capture {
    atomic_uint scope, images, writers;
    pid_t test_pid;
    atomic_bool loaded, incomplete;
    struct site sites[SITES];
};

void report(struct capture *data, int dir, enum scope scope);
