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

/// Starts `path` so that it stays when this app goes: in a session of its own, and answering
/// itself for the files it opens. Nothing is handed down but `input`, as its standard input.
/// Returns its process id, or -1 with `errno` set.
pid_t KDSpawnApart(const char *path, char *const argv[], char *const envp[], int input);

/// Whether anything started by `process` is still running.
int KDHasChildren(pid_t process);

#endif
