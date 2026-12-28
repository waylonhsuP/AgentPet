#include "CMacPTY.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <util.h>
#else
#include <pty.h>
#endif

int ap_pty_spawn(
    const char *exec_path,
    char *const argv[],
    char *const envp[],
    const char *cwd,
    int cols,
    int rows,
    int *out_master_fd,
    pid_t *out_pid
) {
    if (!exec_path || !argv || !out_master_fd || !out_pid) {
        return EINVAL;
    }

    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)(cols > 0 ? cols : 140);
    ws.ws_row = (unsigned short)(rows > 0 ? rows : 40);

    int master_fd = -1;
    int slave_fd = -1;
    if (openpty(&master_fd, &slave_fd, NULL, NULL, &ws) != 0) {
        return errno ? errno : EIO;
    }

    // Ensure master_fd is never leaked to other child processes spawned later.
    int master_flags = fcntl(master_fd, F_GETFD);
    if (master_flags >= 0) {
        (void)fcntl(master_fd, F_SETFD, master_flags | FD_CLOEXEC);
    }

    pid_t pid = fork();
    if (pid < 0) {
        int err = errno ? errno : EAGAIN;
        close(master_fd);
        close(slave_fd);
        return err;
    }

    if (pid == 0) {
        // Child process: strictly async-signal-safe POSIX syscalls only.
        close(master_fd);

        (void)setsid();
        (void)ioctl(slave_fd, TIOCSCTTY, 0);

        (void)dup2(slave_fd, STDIN_FILENO);
        (void)dup2(slave_fd, STDOUT_FILENO);
        (void)dup2(slave_fd, STDERR_FILENO);
        if (slave_fd > STDERR_FILENO) {
            close(slave_fd);
        }

        // Reset default signal dispositions so child responds cleanly to SIGTERM/SIGHUP/SIGINT.
        signal(SIGINT, SIG_DFL);
        signal(SIGQUIT, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGHUP, SIG_DFL);
        signal(SIGPIPE, SIG_DFL);

        if (cwd && cwd[0] != '\0') {
            if (chdir(cwd) != 0) {
                _exit(126);
            }
        }

        if (envp) {
            execve(exec_path, argv, envp);
        } else {
            execv(exec_path, argv);
        }
        _exit(127);
    }

    // Parent process.
    close(slave_fd);
    *out_master_fd = master_fd;
    *out_pid = pid;
    return 0;
}

int ap_pty_set_nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0) {
        return errno ? errno : EBADF;
    }
    if (fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        return errno ? errno : EIO;
    }
    return 0;
}

int ap_pty_resize(int fd, int cols, int rows) {
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)(cols > 0 ? cols : 140);
    ws.ws_row = (unsigned short)(rows > 0 ? rows : 40);
    if (ioctl(fd, TIOCSWINSZ, &ws) != 0) {
        return errno ? errno : EIO;
    }
    return 0;
}

int ap_pty_waitpid_nohang(pid_t pid, int *out_exited, int *out_status) {
    if (out_exited) { *out_exited = 0; }
    if (out_status) { *out_status = 0; }
    if (pid <= 1) { return EINVAL; }

    int status = 0;
    pid_t res = waitpid(pid, &status, WNOHANG);
    if (res == pid) {
        if (out_exited) { *out_exited = 1; }
        if (out_status) { *out_status = status; }
        return 0;
    }
    if (res == 0) {
        return 0;
    }
    if (errno == ECHILD) {
        if (out_exited) { *out_exited = 1; }
        return 0;
    }
    return errno ? errno : EIO;
}
