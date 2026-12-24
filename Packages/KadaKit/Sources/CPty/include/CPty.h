#ifndef CPTY_H
#define CPTY_H

#include <sys/types.h>

/// Starts `path` on a new pseudo terminal, as the leader of a session of its own.
/// Returns its process id and the terminal's near end, or -1 with `errno` set.
///
/// In C because only calls that are safe after `fork` may come before `exec`, and Swift
/// can't promise that.
pid_t KDSpawnOnTerminal(const char *path, char *const argv[], char *const envp[], const char *directory,
                        unsigned short columns, unsigned short rows, int *terminal);

#endif
