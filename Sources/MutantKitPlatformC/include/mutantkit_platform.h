#ifndef MUTANTKIT_PLATFORM_H
#define MUTANTKIT_PLATFORM_H

/// Linux only. Swift's Glibc module does not export `renameat2` (a GNU extension, and
/// variadic `syscall` cannot be called from Swift), so the no-overwrite rename lives here.
///
/// Renames `source` to `destination` only if `destination` does not exist
/// (`renameat2(..., RENAME_NOREPLACE)`, issued as the raw system call so a libc without the
/// wrapper still works). Returns 0 on success, otherwise the `errno` value: `EEXIST` for an
/// occupied destination, `ENOSYS` (kernel) or `EINVAL` (filesystem) when the operation is
/// unsupported. It never retries or falls back to a replacing rename.
int mutantkit_rename_noreplace(const char *source, const char *destination);

/// Linux only. Makes C `stdout` line buffered (`setvbuf(stdout, NULL, _IOLBF, 0)`): Swift 6 rejects
/// any reference to Glibc's `stdout` global, so the call is made from C. Returns 0 on success.
int mutantkit_stdout_line_buffered(void);

/// Linux process handles (kernel >= 5.4; Swift's Glibc exports neither the system calls nor
/// the variadic `prctl`). A pidfd names one process instance for good: unlike a pid it can never
/// be recycled, so a signal sent through it cannot reach a stranger.
///
/// Returns the pidfd, or a negative errno (`-ESRCH` when the pid is gone, `-ENOSYS` on an old kernel).
int mutantkit_pidfd_open(int pid);
/// `pidfd_send_signal`: 0 or the errno (`ESRCH` once the process has terminated).
int mutantkit_pidfd_send_signal(int pidfd, int signal);
/// 1 once the process behind `pidfd` has terminated (exited; a zombie counts), 0 while it runs, negative errno on error.
int mutantkit_pidfd_has_exited(int pidfd);

/// Linux: starts `path` as a new process that is born inside the cgroup `cgroup_dirfd` (`clone3` with
/// `CLONE_INTO_CGROUP | CLONE_PIDFD`), so no descendant can ever exist outside it. The child leads its own process
/// group, has SIGTERM at its default disposition and unblocked, gets `stdout_fd`/`stderr_fd` as descriptors 1 and 2,
/// runs in `working_directory`, and then `execve`s `argv`/`envp`. Everything between the clone and the exec is
/// async-signal-safe. A failure of the clone, the chdir or the exec is reported here and leaves no child behind.
///
/// Returns 0 and sets `*pid_out` and `*pidfd_out` (a pidfd for the child, close-on-exec); a positive errno when the
/// `clone3` itself failed (nothing started); a negative errno when the child failed after the clone (chdir or exec).
int mutantkit_spawn_in_cgroup(const char *path, char *const argv[], char *const envp[], const char *working_directory,
                              int stdout_fd, int stderr_fd, int cgroup_dirfd, int *pid_out, int *pidfd_out);

/// `openat(2)` (variadic in C, so not importable): the descriptor, or a negative errno.
int mutantkit_openat(int dirfd, const char *name, int flags);

/// 1 if `fd` is on a cgroup v2 filesystem, 0 if not, negative errno on error (`fstatfs` is not exported to Swift).
int mutantkit_is_cgroup2(int fd);

/// Linux: `ioctl(FICLONE)` — makes the regular file `dst_fd` (open for writing, empty) share the data blocks of `src_fd`
/// copy-on-write (variadic `ioctl` and the request macro are not importable). 0, or the `errno` (`EOPNOTSUPP`/`EXDEV`/
/// `EINVAL` on a filesystem or pair of files that cannot reflink).
int mutantkit_ficlone(int dst_fd, int src_fd);

/// Linux: whether `path` (a link itself, never its target) carries a POSIX ACL beyond its mode bits, access or default.
/// 1 if it does, 0 if it has none (or the filesystem has no ACL support at all). Any other failure to ask is a
/// negative errno, which a caller that must be sure treats as "has one".
int mutantkit_has_posix_acl(const char *path);

#endif
