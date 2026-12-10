#if defined(__linux__)

#define _GNU_SOURCE
#include "mutantkit_platform.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/types.h>
#include <sys/ioctl.h>
#include <sys/vfs.h>
#include <sys/xattr.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>


#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE (1 << 0)
#endif

int mutantkit_rename_noreplace(const char *source, const char *destination) {
#ifdef SYS_renameat2
    if (syscall(SYS_renameat2, AT_FDCWD, source, AT_FDCWD, destination, RENAME_NOREPLACE) == 0) {
        return 0;
    }
    return errno;
#else
    (void)source;
    (void)destination;
    return ENOSYS;
#endif
}

int mutantkit_stdout_line_buffered(void) {
    return setvbuf(stdout, NULL, _IOLBF, 0);
}

int mutantkit_pidfd_open(int pid) {
#ifdef SYS_pidfd_open
    long fd = syscall(SYS_pidfd_open, pid, 0);
    return fd < 0 ? -errno : (int)fd;
#else
    (void)pid;
    return -ENOSYS;
#endif
}

int mutantkit_pidfd_send_signal(int pidfd, int signal) {
#ifdef SYS_pidfd_send_signal
    return syscall(SYS_pidfd_send_signal, pidfd, signal, NULL, 0) == 0 ? 0 : errno;
#else
    (void)pidfd;
    (void)signal;
    return ENOSYS;
#endif
}

int mutantkit_pidfd_has_exited(int pidfd) {
    struct pollfd entry = { .fd = pidfd, .events = POLLIN, .revents = 0 };
    int rc;
    do {
        rc = poll(&entry, 1, 0);
    } while (rc < 0 && errno == EINTR);
    if (rc < 0) {
        return -errno;
    }
    return rc > 0 && (entry.revents & (POLLIN | POLLHUP)) != 0 ? 1 : 0;
}

/// `struct clone_args` as the kernel defines it (kernel >= 5.7 for `cgroup`); declared here so an older libc header
/// does not decide whether this builds.
struct mutantkit_clone_args {
    uint64_t flags;
    uint64_t pidfd;
    uint64_t child_tid;
    uint64_t parent_tid;
    uint64_t exit_signal;
    uint64_t stack;
    uint64_t stack_size;
    uint64_t tls;
    uint64_t set_tid;
    uint64_t set_tid_size;
    uint64_t cgroup;
};

#define MK_CLONE_PIDFD 0x00001000ULL
#define MK_CLONE_INTO_CGROUP 0x200000000ULL

int mutantkit_spawn_in_cgroup(const char *path, char *const argv[], char *const envp[], const char *working_directory,
                              int stdout_fd, int stderr_fd, int cgroup_dirfd, int *pid_out, int *pidfd_out) {
#ifdef SYS_clone3
    /* Move both output descriptors out of 0..2 so the dup2 calls below can never clobber or alias each other
       (and so a closed stdio does not leave dup2(n, n) with a stale close-on-exec flag). */
    int out_fd = fcntl(stdout_fd, F_DUPFD_CLOEXEC, 3);
    if (out_fd < 0) {
        return errno;
    }
    int err_fd = fcntl(stderr_fd, F_DUPFD_CLOEXEC, 3);
    if (err_fd < 0) {
        int saved_errno = errno;
        close(out_fd);
        return saved_errno;
    }
    int errpipe[2];
    if (pipe2(errpipe, O_CLOEXEC) != 0) {
        int saved_errno = errno;
        close(out_fd);
        close(err_fd);
        return saved_errno;
    }
    sigset_t all, original, child_mask;
    sigfillset(&all);
    /* No handler may run in the child between the clone and the exec. */
    sigprocmask(SIG_SETMASK, &all, &original);
    child_mask = original;
    sigdelset(&child_mask, SIGTERM);
    sigdelset(&child_mask, SIGINT);
    sigdelset(&child_mask, SIGHUP);

    int pidfd = -1;
    struct mutantkit_clone_args args;
    memset(&args, 0, sizeof args);
    args.flags = MK_CLONE_PIDFD | MK_CLONE_INTO_CGROUP;
    args.pidfd = (uint64_t)(uintptr_t)&pidfd;
    args.exit_signal = SIGCHLD;
    args.cgroup = (uint64_t)cgroup_dirfd;

    long pid = syscall(SYS_clone3, &args, sizeof args);
    if (pid == 0) {
        /* Child: async-signal-safe calls only. */
        struct sigaction defaults;
        memset(&defaults, 0, sizeof defaults);
        defaults.sa_handler = SIG_DFL;
        int failure = 0;
        if (setpgid(0, 0) != 0) failure = errno;
        else if (sigaction(SIGTERM, &defaults, NULL) != 0) failure = errno;
        else if (sigaction(SIGINT, &defaults, NULL) != 0) failure = errno;
        else if (sigaction(SIGHUP, &defaults, NULL) != 0) failure = errno;
        else if (dup2(out_fd, STDOUT_FILENO) < 0) failure = errno;
        else if (dup2(err_fd, STDERR_FILENO) < 0) failure = errno;
        else if (chdir(working_directory) != 0) failure = errno;
        else {
            /* Whatever else this process had open must not leak into the child (a concurrent spawn may hold pipe ends). */
#ifdef SYS_close_range
            syscall(SYS_close_range, 3U, ~0U, 4U /* CLOSE_RANGE_CLOEXEC */);
#endif
            sigprocmask(SIG_SETMASK, &child_mask, NULL);
            execve(path, argv, envp);
            failure = errno;
        }
        ssize_t ignored = write(errpipe[1], &failure, sizeof failure);
        (void)ignored;
        _exit(127);
    }
    int saved = errno;
    sigprocmask(SIG_SETMASK, &original, NULL);
    close(errpipe[1]);
    close(out_fd);
    close(err_fd);
    if (pid < 0) {
        close(errpipe[0]);
        return saved;
    }
    int childError = 0;
    ssize_t got;
    do {
        got = read(errpipe[0], &childError, sizeof childError);
    } while (got < 0 && errno == EINTR);
    close(errpipe[0]);
    if (got == (ssize_t)sizeof childError) {
        /* The child failed before the exec: collect it so nothing is left behind. */
        int status;
        while (waitpid((pid_t)pid, &status, 0) < 0 && errno == EINTR) {
        }
        if (pidfd >= 0) close(pidfd);
        return childError != 0 ? -childError : -ECHILD;
    }
    *pid_out = (int)pid;
    *pidfd_out = pidfd;
    return 0;
#else
    (void)path; (void)argv; (void)envp; (void)working_directory;
    (void)stdout_fd; (void)stderr_fd; (void)cgroup_dirfd; (void)pid_out; (void)pidfd_out;
    return ENOSYS;
#endif
}

int mutantkit_openat(int dirfd, const char *name, int flags) {
    int fd = openat(dirfd, name, flags | O_CLOEXEC);
    return fd < 0 ? -errno : fd;
}

int mutantkit_is_cgroup2(int fd) {
    struct statfs info;
    if (fstatfs(fd, &info) != 0) {
        return -errno;
    }
    return info.f_type == 0x63677270 ? 1 : 0; /* CGROUP2_SUPER_MAGIC */
}

#ifndef FICLONE
#define FICLONE _IOW(0x94, 9, int)
#endif

int mutantkit_ficlone(int dst_fd, int src_fd) {
    return ioctl(dst_fd, FICLONE, src_fd) == 0 ? 0 : errno;
}

/* 1 present, 0 absent, negative errno when the answer is unknown. */
static int has_xattr(const char *path, const char *name) {
    if (lgetxattr(path, name, NULL, 0) >= 0) {
        return 1;
    }
    if (errno == ENODATA || errno == ENOTSUP) { /* ENOTSUP == EOPNOTSUPP: no ACL support on this filesystem */
        return 0;
    }
    return -errno;
}

int mutantkit_has_posix_acl(const char *path) {
    int access = has_xattr(path, "system.posix_acl_access");
    if (access != 0) {
        return access;
    }
    return has_xattr(path, "system.posix_acl_default");
}

#endif
