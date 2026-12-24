#include "CPty.h"

#if __APPLE__
#include <TargetConditionals.h>
#endif

#if TARGET_OS_OSX
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>

pid_t KDSpawnOnTerminal(const char *path, char *const argv[], char *const envp[], const char *directory,
                        unsigned short columns, unsigned short rows, int *terminal) {
    struct winsize size = { .ws_row = rows, .ws_col = columns };
    int near, far;
    if (openpty(&near, &far, NULL, NULL, &size) != 0) return -1;
    fcntl(near, F_SETFD, FD_CLOEXEC);
    // Lets the line editor of the terminal itself delete whole characters.
    struct termios modes;
    if (tcgetattr(far, &modes) == 0) {
        modes.c_iflag |= IUTF8;
        tcsetattr(far, TCSANOW, &modes);
    }
    int files = getdtablesize();
    if (files > 10240) files = 10240;

    // No handler of this app may run in the child.
    sigset_t all, before;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &before);
    pid_t child = fork();
    if (child == 0) {
        for (int s = 1; s < NSIG; s++) signal(s, SIG_DFL);
        login_tty(far);
        for (int f = 3; f < files; f++) close(f);
        chdir(directory);
        sigset_t none;
        sigemptyset(&none);
        sigprocmask(SIG_SETMASK, &none, NULL);
        execve(path, argv, envp);
        _exit(127);
    }
    int why = errno;
    pthread_sigmask(SIG_SETMASK, &before, NULL);
    close(far);
    if (child < 0) {
        close(near);
        errno = why;
        return -1;
    }
    *terminal = near;
    return child;
}

pid_t KDSpawnApart(const char *path, char *const argv[], char *const envp[], int input) {
    posix_spawnattr_t attributes;
    posix_spawn_file_actions_t files;
    posix_spawnattr_init(&attributes);
    posix_spawn_file_actions_init(&files);
    sigset_t all, none;
    sigfillset(&all);
    sigemptyset(&none);
    posix_spawnattr_setsigdefault(&attributes, &all);
    posix_spawnattr_setsigmask(&attributes, &none);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
    // Permissions for folders are otherwise looked up with the app that started it, which may
    // be gone by then. Private, so only if it is there.
    int (*disclaim)(posix_spawnattr_t *, int) = dlsym(RTLD_DEFAULT, "responsibility_spawnattrs_setdisclaim");
    if (disclaim) disclaim(&attributes, 1);
    posix_spawn_file_actions_adddup2(&files, input, 0);
    posix_spawn_file_actions_addopen(&files, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0);
    pid_t child = -1;
    int why = posix_spawn(&child, path, &files, &attributes, argv, envp);
    posix_spawn_file_actions_destroy(&files);
    posix_spawnattr_destroy(&attributes);
    if (why == 0) return child;
    errno = why;
    return -1;
}

int KDHasChildren(pid_t process) {
    pid_t some[8];
    return proc_listchildpids(process, some, sizeof some) > 0;
}
#endif
