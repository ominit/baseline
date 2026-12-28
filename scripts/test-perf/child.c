#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 3)
        return 1;
    pid_t child = fork();
    if (child == -1)
        return 1;
    if (child == 0) {
        while (clock() < CLOCKS_PER_SEC / 20) {}
        _exit(0);
    }
    siginfo_t info;
    int flags = WEXITED | (strcmp(argv[2], "unreaped") == 0 ? WNOWAIT : 0);
    return waitid(P_PID, child, &info, flags) || info.si_code != CLD_EXITED || info.si_status;
}
