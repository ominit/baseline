#define _GNU_SOURCE
#include "capture.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static void fail(const char *what) {
    perror(what);
    exit(1);
}

static int fifo(const char *dir, const char *name, const char *key) {
    char *path;
    if (asprintf(&path, "%s/%s", dir, name) < 0 || setenv(key, path, 1) || mkfifo(path, 0600))
        fail("create allocation control pipe");
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0)
        fail("open allocation control pipe");
    free(path);
    return fd;
}

static bool collect(struct capture *data, int control, int ack, pid_t child) {
    bool active = false, sections = false;
    int status;
    for (;;) {
        pid_t done = waitpid(child, &status, WNOHANG);
        if (done == child)
            break;
        if (done < 0 && errno != EINTR)
            fail("wait for test");
        struct pollfd pipe = {.fd = control, .events = POLLIN};
        int result = poll(&pipe, 1, 20);
        if (result < 0 && errno != EINTR)
            fail("wait for section");
        if (result <= 0)
            continue;
        char command[16];
        ssize_t n = read(control, command, sizeof command);
        if (!active && n == 7 && !memcmp(command, "enable\n", 7)) {
            sections = active = true;
            data->scope = SECTION;
        } else if (active && n == 8 && !memcmp(command, "disable\n", 8)) {
            active = false;
            data->scope = OFF;
        } else {
            fprintf(stderr, "Invalid or overlapping allocation sections.\n");
            kill(child, SIGKILL);
            waitpid(child, NULL, 0);
            exit(1);
        }
        if (write(ack, "ack\n", 4) != 4)
            fail("acknowledge section");
    }
    data->scope = STOPPED;
    if (!WIFEXITED(status) || WEXITSTATUS(status)) {
        fprintf(stderr, "Allocation test failed.\n");
        exit(1);
    }
    if (!data->loaded) {
        fprintf(stderr, "Allocation profiler did not load. A dynamically linked glibc test is required.\n");
        exit(1);
    }
    if (active || data->incomplete || data->writers) {
        fprintf(stderr, "Incomplete allocation capture: unfinished section, lost data or profiler capacity exceeded.\n");
        exit(1);
    }
    return sections;
}

int main(int argc, char **argv) {
    if (argc != 5)
        return 1;
    if (getenv("LD_PRELOAD")) {
        fprintf(stderr, "Cannot profile allocations with LD_PRELOAD already set.\n");
        return 1;
    }
    int dir = open(argv[2], O_DIRECTORY | O_CLOEXEC);
    int fd = openat(dir, "capture", O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0 || ftruncate(fd, sizeof(struct capture)))
        fail("create allocation capture");
    struct capture *data = mmap(NULL, sizeof *data, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (data == MAP_FAILED)
        fail("map allocation capture");
    close(fd);
    data->scope = WHOLE;
    int control = fifo(argv[2], "control", "BASELINE_PERF_CONTROL");
    int ack = fifo(argv[2], "ack", "BASELINE_PERF_ACK");
    pid_t child = fork();
    if (child < 0)
        fail("fork");
    if (!child) {
        data->test_pid = getpid();
        if (setenv("LD_PRELOAD", argv[1], 1) || setenv("BASELINE_ALLOC_DIR", argv[2], 1) ||
            setenv("BASELINE_PERF_PROTOCOL", "1", 1) || dup2(STDERR_FILENO, STDOUT_FILENO) < 0)
            fail("prepare allocation test");
        execl(argv[3], argv[3], "--exact", argv[4], NULL);
        fail("exec test");
    }
    bool sections = collect(data, control, ack, child);
    report(data, dir, sections ? SECTION : WHOLE);
    if (fflush(stdout) || ferror(stdout))
        fail("write allocation report");
    return 0;
}
