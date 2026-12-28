#include "CMacPTY.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <util.h>
#else
#include <pty.h>
#endif

// Serializes openpty + CLOEXEC + fork so concurrent Swift threads never inherit each other's
// master/slave PTY descriptors before FD_CLOEXEC is applied.
static pthread_mutex_t g_spawn_mutex = PTHREAD_MUTEX_INITIALIZER;

static void set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
}

static void write_errno_and_exit(int err_pipe_write_fd, int err_code, int exit_status) {
    if (err_pipe_write_fd >= 0) {
        int code = err_code ? err_code : EIO;
        ssize_t ignored = write(err_pipe_write_fd, &code, sizeof(code));
        (void)ignored;
        close(err_pipe_write_fd);
    }
    _exit(exit_status);
}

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

    // Query FD limit before fork() (100% safe outside the post-fork window).
    // macOS commonly sets RLIMIT_NOFILE >= 2560; clamp at 4096 so high FDs are closed cleanly.
    int max_fd = 4096;
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur > 3) {
        if (rl.rlim_cur < (rlim_t)max_fd) {
            max_fd = (int)rl.rlim_cur;
        }
    }

    pthread_mutex_lock(&g_spawn_mutex);

    int master_fd = -1;
    int slave_fd = -1;
    if (openpty(&master_fd, &slave_fd, NULL, NULL, &ws) != 0) {
        int err = errno ? errno : EIO;
        pthread_mutex_unlock(&g_spawn_mutex);
        return err;
    }
    // Mark both ends CLOEXEC immediately so no concurrent spawn can inherit them.
    set_cloexec(master_fd);
    set_cloexec(slave_fd);

    // CLOEXEC error/sync pipe: closes automatically on execve() success, guaranteeing
    // setsid() + TIOCSCTTY + chdir() + execve() have ALL completed before ap_pty_spawn returns.
    int err_pipe[2] = { -1, -1 };
    if (pipe(err_pipe) != 0) {
        int err = errno ? errno : EIO;
        close(master_fd);
        close(slave_fd);
        pthread_mutex_unlock(&g_spawn_mutex);
        return err;
    }
    set_cloexec(err_pipe[0]);
    set_cloexec(err_pipe[1]);

    pid_t pid = fork();
    if (pid < 0) {
        int err = errno ? errno : EAGAIN;
        close(master_fd);
        close(slave_fd);
        close(err_pipe[0]);
        close(err_pipe[1]);
        pthread_mutex_unlock(&g_spawn_mutex);
        return err;
    }

    if (pid == 0) {
        // Child process: strictly async-signal-safe POSIX syscalls only.
        // Never touch g_spawn_mutex or any heap/Swift state here.
        close(master_fd);
        close(err_pipe[0]);

        // Unblock any signals masked by GCD/AppKit threads in the parent.
        sigset_t empty_mask;
        sigemptyset(&empty_mask);
        (void)sigprocmask(SIG_SETMASK, &empty_mask, NULL);

        signal(SIGINT, SIG_DFL);
        signal(SIGQUIT, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGHUP, SIG_DFL);
        signal(SIGPIPE, SIG_DFL);
        signal(SIGTSTP, SIG_DFL);
        signal(SIGTTIN, SIG_DFL);
        signal(SIGTTOU, SIG_DFL);

        if (setsid() < 0) {
            write_errno_and_exit(err_pipe[1], errno, 125);
        }
        (void)ioctl(slave_fd, TIOCSCTTY, 0);

        // dup2 clears FD_CLOEXEC on STDIN/STDOUT/STDERR per POSIX.
        (void)dup2(slave_fd, STDIN_FILENO);
        (void)dup2(slave_fd, STDOUT_FILENO);
        (void)dup2(slave_fd, STDERR_FILENO);

        // Close every other inherited descriptor except the CLOEXEC error pipe.
        for (int fd = 3; fd < max_fd; ++fd) {
            if (fd != err_pipe[1]) {
                close(fd);
            }
        }
        if (slave_fd >= max_fd && slave_fd != err_pipe[1]) {
            close(slave_fd);
        }

        if (cwd && cwd[0] != '\0') {
            if (chdir(cwd) != 0) {
                write_errno_and_exit(err_pipe[1], errno, 126);
            }
        }

        if (envp) {
            execve(exec_path, argv, envp);
        } else {
            execv(exec_path, argv);
        }
        write_errno_and_exit(err_pipe[1], errno, 127);
    }

    // Parent process: close slave & pipe write end, release spawn mutex before waiting on exec.
    close(slave_fd);
    close(err_pipe[1]);
    pthread_mutex_unlock(&g_spawn_mutex);

    int child_err = 0;
    ssize_t nread = 0;
    do {
        nread = read(err_pipe[0], &child_err, sizeof(child_err));
    } while (nread < 0 && errno == EINTR);
    close(err_pipe[0]);

    if (nread > 0) {
        // Child failed before/during execve: reap it immediately so zero zombie remains.
        close(master_fd);
        int status = 0;
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        return child_err ? child_err : EIO;
    }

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
