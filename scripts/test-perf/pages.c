#include <malloc.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 3)
        return 1;
    if (argv[2][0] == '/') {
        pid_t child = fork();
        if (!child) {
            execl(argv[2], argv[2], "--exact", "pages", NULL);
            _exit(1);
        }
        int status;
        return child < 0 || waitpid(child, &status, 0) != child ||
               !WIFEXITED(status) || WEXITSTATUS(status);
    }

    void *a = valloc(101);
    void *b = pvalloc(203);
    if (!a || !b)
        return 1;
    free(a);
    free(b);
    return 0;
}
