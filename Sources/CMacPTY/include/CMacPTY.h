#ifndef CMACPTY_H
#define CMACPTY_H

#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Spawns `exec_path` inside a freshly allocated macOS/POSIX pseudo-terminal
/// with its own session and controlling terminal (`setsid` + `TIOCSCTTY`).
/// Returns 0 on success, or an `errno` value on failure.
int ap_pty_spawn(
    const char *exec_path,
    char *const argv[],
    char *const envp[],
    const char *cwd,
    int cols,
    int rows,
    int *out_master_fd,
    pid_t *out_pid
);

/// Sets O_NONBLOCK on the given file descriptor. Returns 0 on success, or errno.
int ap_pty_set_nonblocking(int fd);

/// Updates the PTY window size. Returns 0 on success, or errno.
int ap_pty_resize(int fd, int cols, int rows);

/// Non-blocking waitpid wrapper. Sets `*out_exited = 1` when child has exited.
int ap_pty_waitpid_nohang(pid_t pid, int *out_exited, int *out_status);

#ifdef __cplusplus
}
#endif

#endif /* CMACPTY_H */
