#include <errno.h>
#include <inttypes.h>
#include <linux/perf_event.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static void fail(const char *what) {
    perror(what);
    exit(2);
}

static int64_t now(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts))
        fail("clock_gettime");
    return ts.tv_sec * INT64_C(1000000000) + ts.tv_nsec;
}

int main(int argc, char **argv) {
    if (argc != 4)
        return 2;
    int gate[2];
    if (pipe(gate))
        fail("pipe");
    pid_t child = fork();
    if (child == -1)
        fail("fork");
    if (!child) {
        close(gate[1]);
        char start;
        if (read(gate[0], &start, 1) != 1)
            _exit(1);
        close(gate[0]);
        if (dup2(STDERR_FILENO, STDOUT_FILENO) == -1)
            fail("redirect test output");
        execl(argv[2], argv[2], "--exact", argv[3], NULL);
        fail("exec test");
    }

    close(gate[0]);
    int fd = -1;
    if (strstr(argv[1], "instructions")) {
        struct perf_event_attr event = {
            .size = sizeof(event),
            .type = PERF_TYPE_HARDWARE,
            .config = PERF_COUNT_HW_INSTRUCTIONS,
            .read_format = PERF_FORMAT_TOTAL_TIME_ENABLED | PERF_FORMAT_TOTAL_TIME_RUNNING,
            .disabled = 1,
            .enable_on_exec = 1,
            .inherit = 1,
            .exclude_kernel = 1,
            .exclude_hv = 1,
        };
        fd = syscall(SYS_perf_event_open, &event, child, -1, -1, 0);
    }

    int status;
    struct rusage usage;
    int64_t start = now();
    if (write(gate[1], "x", 1) != 1)
        fail("start test");
    close(gate[1]);
    while (wait4(child, &status, 0, &usage) == -1)
        if (errno != EINTR)
            fail("wait4");
    int64_t elapsed = now() - start;
    if (!WIFEXITED(status) || WEXITSTATUS(status))
        return 1;
    int64_t cpu = (usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * INT64_C(1000000)
        + usage.ru_utime.tv_usec + usage.ru_stime.tv_usec;
    printf("%" PRId64 " duration_time\n%" PRId64 " task-clock-ns\n%ld KiB\n",
           elapsed, cpu * 1000, usage.ru_maxrss);
    if (fd != -1) {
        struct {
            uint64_t instructions, enabled, running;
        } count;
        if (read(fd, &count, sizeof(count)) == sizeof(count) && count.enabled == count.running)
            printf("%" PRIu64 " instructions\n", count.instructions);
    }
    return 0;
}
