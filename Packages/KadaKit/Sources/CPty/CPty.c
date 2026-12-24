#include "CPty.h"

#if __APPLE__
#include <TargetConditionals.h>
#endif

#if TARGET_OS_OSX
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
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
#endif
