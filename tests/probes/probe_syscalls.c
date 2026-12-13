#define _GNU_SOURCE

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* Fallback definitions for glibc / Alpine musl compatibility on x86_64. */
#ifndef F_OFD_GETLK
#define F_OFD_GETLK 36
#endif
#ifndef F_OFD_SETLK
#define F_OFD_SETLK 37
#endif
#ifndef F_OFD_SETLKW
#define F_OFD_SETLKW 38
#endif

#ifndef AT_EMPTY_PATH
#define AT_EMPTY_PATH 0x1000
#endif

#ifndef UTIME_NOW
#define UTIME_NOW ((1l << 30) - 1l)
#endif
#ifndef UTIME_OMIT
#define UTIME_OMIT ((1l << 30) - 2l)
#endif

#ifndef CLOCK_BOOTTIME
#define CLOCK_BOOTTIME 7
#endif

#ifndef CLOSE_RANGE_CLOEXEC
#define CLOSE_RANGE_CLOEXEC (1U << 2)
#endif

#ifndef MFD_CLOEXEC
#define MFD_CLOEXEC 0x0001U
#endif
#ifndef MFD_ALLOW_SEALING
#define MFD_ALLOW_SEALING 0x0002U
#endif
#ifndef MFD_EXEC
#define MFD_EXEC 0x0010U
#endif

#ifndef F_ADD_SEALS
#define F_ADD_SEALS 1033
#endif
#ifndef F_GET_SEALS
#define F_GET_SEALS 1034
#endif
#ifndef F_SEAL_SEAL
#define F_SEAL_SEAL 0x0001
#endif
#ifndef F_SEAL_SHRINK
#define F_SEAL_SHRINK 0x0002
#endif
#ifndef F_SEAL_GROW
#define F_SEAL_GROW 0x0004
#endif
#ifndef F_SEAL_WRITE
#define F_SEAL_WRITE 0x0008
#endif

#ifndef STATX_BASIC_STATS
#define STATX_BASIC_STATS 0x000007ffU
#endif

#if defined(__x86_64__)
#ifndef SYS_pread64
#define SYS_pread64 17
#endif
#ifndef SYS_getdents64
#define SYS_getdents64 217
#endif
#ifndef SYS_memfd_create
#define SYS_memfd_create 319
#endif
#ifndef SYS_statx
#define SYS_statx 332
#endif
#ifndef SYS_pidfd_send_signal
#define SYS_pidfd_send_signal 424
#endif
#ifndef SYS_pidfd_open
#define SYS_pidfd_open 434
#endif
#ifndef SYS_close_range
#define SYS_close_range 436
#endif
#endif /* __x86_64__ */

struct probe_statx_timestamp {
    int64_t tv_sec;
    uint32_t tv_nsec;
    int32_t reserved;
};

struct probe_statx {
    uint32_t stx_mask;
    uint32_t stx_blksize;
    uint64_t stx_attributes;
    uint32_t stx_nlink;
    uint32_t stx_uid;
    uint32_t stx_gid;
    uint16_t stx_mode;
    uint16_t spare0[1];
    uint64_t stx_ino;
    uint64_t stx_size;
    uint64_t stx_blocks;
    uint64_t stx_attributes_mask;
    struct probe_statx_timestamp stx_atime;
    struct probe_statx_timestamp stx_btime;
    struct probe_statx_timestamp stx_ctime;
    struct probe_statx_timestamp stx_mtime;
    uint32_t stx_rdev_major;
    uint32_t stx_rdev_minor;
    uint32_t stx_dev_major;
    uint32_t stx_dev_minor;
    uint64_t stx_mnt_id;
    uint32_t stx_dio_mem_align;
    uint32_t stx_dio_offset_align;
    uint64_t spare3[12];
};

_Static_assert(sizeof(struct probe_statx) == 256, "Linux ABI statx must be 256 bytes");

enum probe_status {
    STATUS_PASS = 0,
    STATUS_WARN = 1,
    STATUS_FAIL = 2,
};

struct probe_result {
    enum probe_status status;
    char detail[512];
};

static void set_result(struct probe_result *res, enum probe_status st, const char *fmt, ...) {
    va_list ap;
    res->status = st;
    va_start(ap, fmt);
    vsnprintf(res->detail, sizeof(res->detail), fmt, ap);
    va_end(ap);
    for (size_t i = 0; res->detail[i] != '\0'; ++i) {
        if (res->detail[i] == '|' || res->detail[i] == '\n' || res->detail[i] == '\r') {
            res->detail[i] = ' ';
        }
    }
}

static const char *status_str(enum probe_status st) {
    switch (st) {
    case STATUS_PASS:
        return "PASS";
    case STATUS_WARN:
        return "WARN";
    case STATUS_FAIL:
    default:
        return "FAIL";
    }
}

static int make_path(char *dst, size_t dst_sz, const char *dir, const char *name) {
    int n = snprintf(dst, dst_sz, "%s/%s", dir, name);
    if (n < 0 || (size_t)n >= dst_sz) {
        errno = ENAMETOOLONG;
        return -1;
    }
    return 0;
}

static int write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, p + off, len - off);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static ssize_t read_all_short(int fd, void *buf, size_t cap) {
    uint8_t *p = (uint8_t *)buf;
    size_t total = 0;
    while (total < cap) {
        ssize_t n = read(fd, p + total, cap - total);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (n == 0) {
            break;
        }
        total += (size_t)n;
    }
    return (ssize_t)total;
}

static int rm_rf(const char *path) {
    struct stat st;
    if (lstat(path, &st) != 0) {
        return (errno == ENOENT) ? 0 : -1;
    }
    if (!S_ISDIR(st.st_mode)) {
        return unlink(path);
    }
    DIR *d = opendir(path);
    if (!d) {
        return -1;
    }
    struct dirent *ent;
    int rc = 0;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) {
            continue;
        }
        char child[PATH_MAX];
        if (make_path(child, sizeof(child), path, ent->d_name) == 0) {
            if (rm_rf(child) != 0) {
                rc = -1;
            }
        } else {
            rc = -1;
        }
    }
    closedir(d);
    if (rmdir(path) != 0) {
        rc = -1;
    }
    return rc;
}

static int create_probe_tmpdir(char *out, size_t out_sz) {
    int n = snprintf(out, out_sz, "/tmp/omp-probe-%ld-XXXXXX", (long)getpid());
    if (n < 0 || (size_t)n >= out_sz) {
        errno = ENAMETOOLONG;
        return -1;
    }
    if (mkdtemp(out) == NULL) {
        return -1;
    }
    return 0;
}

static int waitpid_retry(pid_t pid, int *status) {
    for (;;) {
        pid_t r = waitpid(pid, status, 0);
        if (r < 0 && errno == EINTR) {
            continue;
        }
        return (r == pid) ? 0 : -1;
    }
}

/* 1) ofd_lock: OFD lock persists across close of reopened /proc/self/fd/<fd> + /proc/locks readability. */
static void probe_ofd_lock(const char *tmpdir, struct probe_result *res) {
    char path[PATH_MAX];
    if (make_path(path, sizeof(path), tmpdir, "ofd.lock") != 0) {
        set_result(res, STATUS_FAIL, "path error: %s", strerror(errno));
        return;
    }

    int fd1 = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd1 < 0) {
        set_result(res, STATUS_FAIL, "open failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }
    if (write_all(fd1, "lock", 4) != 0) {
        int e = errno;
        close(fd1);
        set_result(res, STATUS_FAIL, "write failed: errno=%d (%s)", e, strerror(e));
        return;
    }

    struct flock fl;
    memset(&fl, 0, sizeof(fl));
    fl.l_type = F_WRLCK;
    fl.l_whence = SEEK_SET;
    fl.l_start = 0;
    fl.l_len = 0;
    fl.l_pid = 0;

    if (fcntl(fd1, F_OFD_SETLK, &fl) != 0) {
        int e = errno;
        close(fd1);
        set_result(res, STATUS_FAIL, "fcntl(F_OFD_SETLK) failed: errno=%d (%s)", e, strerror(e));
        return;
    }

    char proc_fd[64];
    snprintf(proc_fd, sizeof(proc_fd), "/proc/self/fd/%d", fd1);
    int fd2 = open(proc_fd, O_RDWR | O_CLOEXEC);
    if (fd2 < 0) {
        int e = errno;
        close(fd1);
        set_result(res, STATUS_FAIL, "reopen %s failed: errno=%d (%s)", proc_fd, e, strerror(e));
        return;
    }
    /* Closing fd2 MUST NOT release the OFD lock owned by fd1. */
    close(fd2);

    bool proc_locks_ok = false;
    int proc_locks_errno = 0;
    int lfd = open("/proc/locks", O_RDONLY | O_CLOEXEC);
    if (lfd >= 0) {
        char lbuf[256];
        ssize_t n = read(lfd, lbuf, sizeof(lbuf) - 1);
        if (n >= 0) {
            proc_locks_ok = true;
        } else {
            proc_locks_errno = errno;
        }
        close(lfd);
    } else {
        proc_locks_errno = errno;
    }

    pid_t pid = fork();
    if (pid < 0) {
        int e = errno;
        close(fd1);
        set_result(res, STATUS_FAIL, "fork failed: errno=%d (%s)", e, strerror(e));
        return;
    }
    if (pid == 0) {
        int cfd = open(path, O_RDWR | O_CLOEXEC);
        if (cfd < 0) {
            _exit(10);
        }
        struct flock chk;
        memset(&chk, 0, sizeof(chk));
        chk.l_type = F_WRLCK;
        chk.l_whence = SEEK_SET;
        chk.l_start = 0;
        chk.l_len = 0;
        chk.l_pid = 0;
        if (fcntl(cfd, F_OFD_GETLK, &chk) != 0) {
            _exit(11);
        }
        if (chk.l_type != F_WRLCK) {
            /* Lock was unexpectedly released when parent closed fd2. */
            _exit(12);
        }
        struct flock try_lk;
        memset(&try_lk, 0, sizeof(try_lk));
        try_lk.l_type = F_WRLCK;
        try_lk.l_whence = SEEK_SET;
        try_lk.l_start = 0;
        try_lk.l_len = 0;
        try_lk.l_pid = 0;
        if (fcntl(cfd, F_OFD_SETLK, &try_lk) == 0) {
            _exit(13);
        }
        if (errno != EAGAIN && errno != EACCES) {
            _exit(14);
        }
        close(cfd);
        _exit(0);
    }

    int status = 0;
    int wrc = waitpid_retry(pid, &status);
    fl.l_type = F_UNLCK;
    (void)fcntl(fd1, F_OFD_SETLK, &fl);
    close(fd1);

    if (wrc != 0 || !WIFEXITED(status)) {
        set_result(res, STATUS_FAIL, "child check failed abnormally (status=0x%x)", status);
        return;
    }
    int code = WEXITSTATUS(status);
    if (code != 0) {
        const char *why = "unknown";
        if (code == 10) why = "child open failed";
        else if (code == 11) why = "child F_OFD_GETLK failed";
        else if (code == 12) why = "OFD lock lost after closing reopened fd";
        else if (code == 13) why = "child unexpectedly acquired conflicting F_OFD_SETLK";
        else if (code == 14) why = "child F_OFD_SETLK returned unexpected errno";
        set_result(res, STATUS_FAIL, "%s (code=%d)", why, code);
        return;
    }

    if (!proc_locks_ok) {
        set_result(res, STATUS_WARN,
                   "OFD lock preserved across fd close, but /proc/locks unreadable (errno=%d %s)",
                   proc_locks_errno, strerror(proc_locks_errno));
        return;
    }
    set_result(res, STATUS_PASS, "OFD lock preserved across reopened fd close; /proc/locks readable");
}

/* 2) abstract_unix_dgram: connect("\0omp-file-lock-probe") must return ECONNREFUSED. */
static void probe_abstract_unix_dgram(const char *tmpdir, struct probe_result *res) {
    (void)tmpdir;
    int fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        set_result(res, STATUS_FAIL, "socket(AF_UNIX, SOCK_DGRAM) failed: errno=%d (%s)",
                   errno, strerror(errno));
        return;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    const char name[] = "omp-file-lock-probe";
    addr.sun_path[0] = '\0';
    memcpy(addr.sun_path + 1, name, sizeof(name) - 1);
    socklen_t addrlen = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + (sizeof(name) - 1));

    int rc = connect(fd, (const struct sockaddr *)&addr, addrlen);
    int e = errno;
    close(fd);

    if (rc == 0) {
        set_result(res, STATUS_FAIL, "connect unexpectedly succeeded on unbound abstract socket");
        return;
    }
    if (e == ECONNREFUSED) {
        set_result(res, STATUS_PASS, "connect returned ECONNREFUSED as required");
        return;
    }
    set_result(res, STATUS_FAIL, "expected ECONNREFUSED, got errno=%d (%s)", e, strerror(e));
}

/* 3) unix_stream_peercred: bind + lstat(S_IFSOCK) + chmod(0600) + listen/connect/accept + SO_PEERCRED + shutdown(SHUT_WR). */
static void probe_unix_stream_peercred(const char *tmpdir, struct probe_result *res) {
    char sock_path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    if (make_path(sock_path, sizeof(sock_path), tmpdir, "peercred.sock") != 0) {
        set_result(res, STATUS_FAIL, "socket path too long");
        return;
    }

    int srv = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    int cli = -1;
    int acc = -1;
    if (srv < 0) {
        set_result(res, STATUS_FAIL, "server socket failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, sock_path, strlen(sock_path) + 1);
    socklen_t addrlen = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + strlen(sock_path) + 1);

    if (bind(srv, (const struct sockaddr *)&addr, addrlen) != 0) {
        set_result(res, STATUS_FAIL, "bind failed: errno=%d (%s)", errno, strerror(errno));
        goto out;
    }

    struct stat st;
    memset(&st, 0, sizeof(st));
    if (lstat(sock_path, &st) != 0 || !S_ISSOCK(st.st_mode)) {
        set_result(res, STATUS_FAIL, "lstat failed or mode not S_IFSOCK (mode=0%o errno=%d)",
                   (unsigned)st.st_mode, errno);
        goto out;
    }

    if (chmod(sock_path, 0600) != 0) {
        set_result(res, STATUS_FAIL, "chmod(0600) failed: errno=%d (%s)", errno, strerror(errno));
        goto out;
    }
    if (lstat(sock_path, &st) != 0 || (st.st_mode & 0777) != 0600) {
        set_result(res, STATUS_FAIL, "mode after chmod expected 0600, got 0%o", (unsigned)(st.st_mode & 0777));
        goto out;
    }

    if (listen(srv, 4) != 0) {
        set_result(res, STATUS_FAIL, "listen failed: errno=%d (%s)", errno, strerror(errno));
        goto out;
    }

    cli = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (cli < 0) {
        set_result(res, STATUS_FAIL, "client socket failed: errno=%d (%s)", errno, strerror(errno));
        goto out;
    }
    if (connect(cli, (const struct sockaddr *)&addr, addrlen) != 0) {
        set_result(res, STATUS_FAIL, "connect failed: errno=%d (%s)", errno, strerror(errno));
        goto out;
    }

    acc = accept(srv, NULL, NULL);
    if (acc < 0) {
        set_result(res, STATUS_FAIL, "accept failed: errno=%d (%s)", errno, strerror(errno));
        goto out;
    }

    struct ucred cred;
    memset(&cred, 0, sizeof(cred));
    socklen_t clen = sizeof(cred);
    if (getsockopt(acc, SOL_SOCKET, SO_PEERCRED, &cred, &clen) != 0) {
        set_result(res, STATUS_FAIL, "getsockopt(SO_PEERCRED) failed: errno=%d (%s)", errno, strerror(errno));
        goto out;
    }
    if (cred.uid != geteuid()) {
        set_result(res, STATUS_FAIL, "SO_PEERCRED uid mismatch: got=%u expected=%u",
                   (unsigned)cred.uid, (unsigned)geteuid());
        goto out;
    }

    if (write_all(cli, "ping", 4) != 0) {
        set_result(res, STATUS_FAIL, "client write failed: errno=%d (%s)", errno, strerror(errno));
        goto out;
    }
    if (shutdown(cli, SHUT_WR) != 0) {
        set_result(res, STATUS_FAIL, "shutdown(SHUT_WR) failed: errno=%d (%s)", errno, strerror(errno));
        goto out;
    }

    char buf[16];
    ssize_t n = read_all_short(acc, buf, sizeof(buf));
    if (n != 4 || memcmp(buf, "ping", 4) != 0) {
        set_result(res, STATUS_FAIL, "server recv after SHUT_WR mismatch: n=%zd", n);
        goto out;
    }

    if (write_all(acc, "pong", 4) != 0 || shutdown(acc, SHUT_WR) != 0) {
        set_result(res, STATUS_FAIL, "server reply/shutdown failed: errno=%d (%s)", errno, strerror(errno));
        goto out;
    }
    n = read_all_short(cli, buf, sizeof(buf));
    if (n != 4 || memcmp(buf, "pong", 4) != 0) {
        set_result(res, STATUS_FAIL, "client recv reply mismatch: n=%zd", n);
        goto out;
    }

    set_result(res, STATUS_PASS, "S_IFSOCK+chmod(0600)+SO_PEERCRED(uid=%u,pid=%ld)+SHUT_WR ok",
               (unsigned)cred.uid, (long)cred.pid);

out:
    if (acc >= 0) close(acc);
    if (cli >= 0) close(cli);
    if (srv >= 0) close(srv);
    unlink(sock_path);
}

/* 4) linkat_eexist: O_CREAT|O_EXCL(0600) + linkat publish + duplicate linkat returns EEXIST. */
static void probe_linkat_eexist(const char *tmpdir, struct probe_result *res) {
    char src[PATH_MAX], dst[PATH_MAX];
    if (make_path(src, sizeof(src), tmpdir, "publish.tmp") != 0 ||
        make_path(dst, sizeof(dst), tmpdir, "publish.final") != 0) {
        set_result(res, STATUS_FAIL, "path error");
        return;
    }

    int fd = open(src, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0) {
        set_result(res, STATUS_FAIL, "open(O_CREAT|O_EXCL) failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }
    if (write_all(fd, "payload", 7) != 0) {
        int e = errno;
        close(fd);
        set_result(res, STATUS_FAIL, "write failed: errno=%d (%s)", e, strerror(e));
        return;
    }
    close(fd);

    if (linkat(AT_FDCWD, src, AT_FDCWD, dst, 0) != 0) {
        set_result(res, STATUS_FAIL, "first linkat failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }

    errno = 0;
    int rc2 = linkat(AT_FDCWD, src, AT_FDCWD, dst, 0);
    int e2 = errno;
    if (rc2 == 0 || e2 != EEXIST) {
        set_result(res, STATUS_FAIL, "second linkat expected EEXIST, got rc=%d errno=%d (%s)",
                   rc2, e2, strerror(e2));
        return;
    }

    struct stat st;
    memset(&st, 0, sizeof(st));
    if (lstat(dst, &st) != 0 || st.st_nlink < 2 || st.st_size != 7) {
        set_result(res, STATUS_FAIL, "published file stat mismatch (nlink=%lu size=%lld)",
                   (unsigned long)st.st_nlink, (long long)st.st_size);
        return;
    }
    set_result(res, STATUS_PASS, "linkat atomic publish ok; duplicate returned EEXIST");
}

/* 5) waitid_wnowait: waitid(WNOWAIT) observes exit 42 without reaping; waitpid reaps afterward. */
static void probe_waitid_wnowait(const char *tmpdir, struct probe_result *res) {
    (void)tmpdir;
    pid_t pid = fork();
    if (pid < 0) {
        set_result(res, STATUS_FAIL, "fork failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }
    if (pid == 0) {
        _exit(42);
    }

    siginfo_t si;
    memset(&si, 0, sizeof(si));
    int wrc;
    do {
        wrc = waitid(P_PID, (id_t)pid, &si, WEXITED | WNOWAIT);
    } while (wrc < 0 && errno == EINTR);

    if (wrc != 0) {
        int e = errno;
        int dummy = 0;
        (void)waitpid_retry(pid, &dummy);
        set_result(res, STATUS_FAIL, "waitid(WEXITED|WNOWAIT) failed: errno=%d (%s)", e, strerror(e));
        return;
    }

    if (si.si_pid != pid || si.si_code != CLD_EXITED || si.si_status != 42) {
        int dummy = 0;
        (void)waitpid_retry(pid, &dummy);
        set_result(res, STATUS_FAIL, "waitid mismatch: si_pid=%ld (exp %ld) si_code=%d si_status=%d",
                   (long)si.si_pid, (long)pid, si.si_code, si.si_status);
        return;
    }

    int status = 0;
    pid_t r;
    do {
        r = waitpid(pid, &status, 0);
    } while (r < 0 && errno == EINTR);

    if (r != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 42) {
        set_result(res, STATUS_FAIL,
                   "second reap via waitpid failed (WNOWAIT may not have preserved zombie): r=%ld errno=%d status=0x%x",
                   (long)r, errno, status);
        return;
    }

    set_result(res, STATUS_PASS, "waitid(WNOWAIT) saw pid=%ld status=42; waitpid reaped zombie", (long)pid);
}

/* 6) pidfd_ops: SYS_pidfd_open + poll/epoll + SYS_pidfd_send_signal. */
static void probe_pidfd_ops(const char *tmpdir, struct probe_result *res) {
    (void)tmpdir;
#ifndef SYS_pidfd_open
    set_result(res, STATUS_FAIL, "SYS_pidfd_open undefined on this architecture");
    return;
#else
    pid_t pid = fork();
    if (pid < 0) {
        set_result(res, STATUS_FAIL, "fork failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }
    if (pid == 0) {
        alarm(10);
        for (;;) {
            pause();
        }
        _exit(0);
    }

    int pidfd = (int)syscall(SYS_pidfd_open, pid, 0U);
    if (pidfd < 0) {
        int e = errno;
        kill(pid, SIGKILL);
        int st = 0;
        (void)waitpid_retry(pid, &st);
        set_result(res, STATUS_FAIL, "SYS_pidfd_open failed: errno=%d (%s)", e, strerror(e));
        return;
    }

    struct pollfd pfd;
    pfd.fd = pidfd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pre_poll = poll(&pfd, 1, 0);
    if (pre_poll != 0) {
        int e = errno;
        close(pidfd);
        kill(pid, SIGKILL);
        int st = 0;
        (void)waitpid_retry(pid, &st);
        set_result(res, STATUS_FAIL, "pre-exit poll(pidfd) expected 0, got %d (errno=%d)", pre_poll, e);
        return;
    }

    int epfd = epoll_create1(EPOLL_CLOEXEC);
    if (epfd < 0) {
        int e = errno;
        close(pidfd);
        kill(pid, SIGKILL);
        int st = 0;
        (void)waitpid_retry(pid, &st);
        set_result(res, STATUS_FAIL, "epoll_create1 failed: errno=%d (%s)", e, strerror(e));
        return;
    }
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = EPOLLIN;
    ev.data.fd = pidfd;
    if (epoll_ctl(epfd, EPOLL_CTL_ADD, pidfd, &ev) != 0) {
        int e = errno;
        close(epfd);
        close(pidfd);
        kill(pid, SIGKILL);
        int st = 0;
        (void)waitpid_retry(pid, &st);
        set_result(res, STATUS_FAIL, "epoll_ctl(ADD, pidfd) failed: errno=%d (%s)", e, strerror(e));
        return;
    }

    if (syscall(SYS_pidfd_send_signal, pidfd, SIGTERM, NULL, 0U) != 0) {
        int e = errno;
        close(epfd);
        close(pidfd);
        kill(pid, SIGKILL);
        int st = 0;
        (void)waitpid_retry(pid, &st);
        set_result(res, STATUS_FAIL, "SYS_pidfd_send_signal failed: errno=%d (%s)", e, strerror(e));
        return;
    }

    pfd.revents = 0;
    int prc;
    do {
        prc = poll(&pfd, 1, 2000);
    } while (prc < 0 && errno == EINTR);

    struct epoll_event out_ev;
    int erc;
    do {
        erc = epoll_wait(epfd, &out_ev, 1, 1000);
    } while (erc < 0 && errno == EINTR);

    int status = 0;
    int wrc = waitpid_retry(pid, &status);
    close(epfd);
    close(pidfd);

    if (prc <= 0 || !(pfd.revents & POLLIN)) {
        set_result(res, STATUS_FAIL, "poll(pidfd) after SIGTERM failed: prc=%d revents=0x%x", prc, pfd.revents);
        return;
    }
    if (erc <= 0 || !(out_ev.events & EPOLLIN)) {
        set_result(res, STATUS_FAIL, "epoll_wait(pidfd) after SIGTERM failed: erc=%d events=0x%x",
                   erc, out_ev.events);
        return;
    }
    if (wrc != 0 || !WIFSIGNALED(status) || WTERMSIG(status) != SIGTERM) {
        set_result(res, STATUS_FAIL, "child termination mismatch: wrc=%d status=0x%x", wrc, status);
        return;
    }

    set_result(res, STATUS_PASS, "pidfd_open + poll/epoll + pidfd_send_signal(SIGTERM) + reap ok");
#endif
}

/* 7) statx_fstatat_getdents: statx, fstatat(AT_EMPTY_PATH), getdents64 d_type, dir mtime/ctime, utimensat. */
static void probe_statx_fstatat_getdents(const char *tmpdir, struct probe_result *res) {
    char dirp[PATH_MAX], regp[PATH_MAX], subp[PATH_MAX], lnkp[PATH_MAX], touchp[PATH_MAX];
    if (make_path(dirp, sizeof(dirp), tmpdir, "fs_probe") != 0 ||
        make_path(regp, sizeof(regp), dirp, "regfile") != 0 ||
        make_path(subp, sizeof(subp), dirp, "subdir") != 0 ||
        make_path(lnkp, sizeof(lnkp), dirp, "lnk") != 0 ||
        make_path(touchp, sizeof(touchp), dirp, "ephemeral") != 0) {
        set_result(res, STATUS_FAIL, "path error");
        return;
    }

    if (mkdir(dirp, 0700) != 0 || mkdir(subp, 0700) != 0) {
        set_result(res, STATUS_FAIL, "mkdir failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }
    int rfd = open(regp, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (rfd < 0 || write_all(rfd, "abc", 3) != 0) {
        int e = errno;
        if (rfd >= 0) close(rfd);
        set_result(res, STATUS_FAIL, "create regfile failed: errno=%d (%s)", e, strerror(e));
        return;
    }
    if (symlink("regfile", lnkp) != 0) {
        int e = errno;
        close(rfd);
        set_result(res, STATUS_FAIL, "symlink failed: errno=%d (%s)", e, strerror(e));
        return;
    }

    /* A. SYS_statx */
    bool statx_warn = false;
    int statx_errno = 0;
    struct probe_statx stx;
    memset(&stx, 0, sizeof(stx));
    long sret = syscall(SYS_statx, AT_FDCWD, regp, 0, STATX_BASIC_STATS, &stx);
    if (sret == 0) {
        if (stx.stx_size != 3 || !S_ISREG(stx.stx_mode)) {
            close(rfd);
            set_result(res, STATUS_FAIL, "statx values mismatch: size=%" PRIu64 " mode=0%o",
                       stx.stx_size, (unsigned)stx.stx_mode);
            return;
        }
    } else {
        statx_errno = errno;
        if (statx_errno == ENOSYS || statx_errno == EPERM) {
            statx_warn = true;
        } else {
            close(rfd);
            set_result(res, STATUS_FAIL, "SYS_statx failed: errno=%d (%s)",
                       statx_errno, strerror(statx_errno));
            return;
        }
    }

    /* B. fstatat(AT_EMPTY_PATH) */
    struct stat st;
    memset(&st, 0, sizeof(st));
    if (fstatat(rfd, "", &st, AT_EMPTY_PATH) != 0 || st.st_size != 3 || !S_ISREG(st.st_mode)) {
        int e = errno;
        close(rfd);
        set_result(res, STATUS_FAIL, "fstatat(AT_EMPTY_PATH) failed: errno=%d (%s) size=%lld",
                   e, strerror(e), (long long)st.st_size);
        return;
    }
    close(rfd);

    /* C. SYS_getdents64 d_type check */
    int dfd = open(dirp, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dfd < 0) {
        set_result(res, STATUS_FAIL, "open(O_DIRECTORY) failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }
    bool saw_reg = false, saw_dir = false, saw_lnk = false;
    uint8_t dbuf[4096];
    for (;;) {
        long nread = syscall(SYS_getdents64, dfd, dbuf, sizeof(dbuf));
        if (nread < 0) {
            int e = errno;
            close(dfd);
            set_result(res, STATUS_FAIL, "SYS_getdents64 failed: errno=%d (%s)", e, strerror(e));
            return;
        }
        if (nread == 0) {
            break;
        }
        long bpos = 0;
        while (bpos + 19 < nread) {
            uint16_t reclen = 0;
            uint8_t dtype = 0;
            memcpy(&reclen, dbuf + bpos + 16, sizeof(reclen));
            dtype = dbuf[bpos + 18];
            const char *name = (const char *)(dbuf + bpos + 19);
            if (reclen < 20 || bpos + reclen > nread) {
                break;
            }
            if (strcmp(name, "regfile") == 0 && dtype == DT_REG) saw_reg = true;
            else if (strcmp(name, "subdir") == 0 && dtype == DT_DIR) saw_dir = true;
            else if (strcmp(name, "lnk") == 0 && dtype == DT_LNK) saw_lnk = true;
            bpos += reclen;
        }
    }
    close(dfd);
    if (!saw_reg || !saw_dir || !saw_lnk) {
        set_result(res, STATUS_FAIL, "getdents64 d_type missing: reg=%d dir=%d lnk=%d",
                   (int)saw_reg, (int)saw_dir, (int)saw_lnk);
        return;
    }

    /* D. Parent directory mtime/ctime updates on create & unlink */
    struct timespec past[2];
    past[0].tv_sec = 1600000000;
    past[0].tv_nsec = 0;
    past[1].tv_sec = 1600000000;
    past[1].tv_nsec = 0;
    if (utimensat(AT_FDCWD, dirp, past, 0) != 0) {
        set_result(res, STATUS_FAIL, "utimensat(dir) setup failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }
    struct stat d_before, d_after_create, d_after_unlink;
    if (stat(dirp, &d_before) != 0) {
        set_result(res, STATUS_FAIL, "stat(dir) before create failed: errno=%d", errno);
        return;
    }
    int tfd = open(touchp, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (tfd < 0) {
        set_result(res, STATUS_FAIL, "create ephemeral file failed: errno=%d", errno);
        return;
    }
    close(tfd);
    if (stat(dirp, &d_after_create) != 0) {
        set_result(res, STATUS_FAIL, "stat(dir) after create failed: errno=%d", errno);
        return;
    }
    if (d_after_create.st_mtim.tv_sec <= 1600000000 ||
        d_after_create.st_ctim.tv_sec < d_before.st_ctim.tv_sec) {
        set_result(res, STATUS_FAIL, "parent dir mtime/ctime did not update on create (mtime=%lld)",
                   (long long)d_after_create.st_mtim.tv_sec);
        return;
    }

    if (utimensat(AT_FDCWD, dirp, past, 0) != 0) {
        set_result(res, STATUS_FAIL, "utimensat(dir) reset failed: errno=%d", errno);
        return;
    }
    if (unlink(touchp) != 0 || stat(dirp, &d_after_unlink) != 0) {
        set_result(res, STATUS_FAIL, "unlink/stat(dir) failed: errno=%d", errno);
        return;
    }
    if (d_after_unlink.st_mtim.tv_sec <= 1600000000 ||
        d_after_unlink.st_ctim.tv_sec < d_before.st_ctim.tv_sec) {
        set_result(res, STATUS_FAIL, "parent dir mtime/ctime did not update on unlink (mtime=%lld)",
                   (long long)d_after_unlink.st_mtim.tv_sec);
        return;
    }

    /* E. utimensat(UTIME_OMIT / UTIME_NOW) */
    struct timespec fixed[2];
    fixed[0].tv_sec = 1500000000;
    fixed[0].tv_nsec = 0;
    fixed[1].tv_sec = 1600000000;
    fixed[1].tv_nsec = 0;
    if (utimensat(AT_FDCWD, regp, fixed, 0) != 0) {
        set_result(res, STATUS_FAIL, "utimensat(fixed) failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }
    struct timespec omit_now[2];
    omit_now[0].tv_sec = 0;
    omit_now[0].tv_nsec = UTIME_OMIT;
    omit_now[1].tv_sec = 0;
    omit_now[1].tv_nsec = UTIME_NOW;
    if (utimensat(AT_FDCWD, regp, omit_now, 0) != 0) {
        set_result(res, STATUS_FAIL, "utimensat(UTIME_OMIT/NOW) failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }
    struct stat rst;
    if (stat(regp, &rst) != 0) {
        set_result(res, STATUS_FAIL, "stat(regfile) after utimensat failed: errno=%d", errno);
        return;
    }
    if (rst.st_atim.tv_sec != 1500000000 || rst.st_mtim.tv_sec <= 1600000000) {
        set_result(res, STATUS_FAIL, "utimensat(OMIT/NOW) mismatch: atime=%lld mtime=%lld",
                   (long long)rst.st_atim.tv_sec, (long long)rst.st_mtim.tv_sec);
        return;
    }

    if (statx_warn) {
        set_result(res, STATUS_WARN,
                   "statx returned errno=%d (%s, fallback ok); fstatat+getdents64+dir-mtime+utimensat ok",
                   statx_errno, strerror(statx_errno));
        return;
    }
    set_result(res, STATUS_PASS, "statx + fstatat(AT_EMPTY_PATH) + getdents64(d_type) + dir mtime/ctime + utimensat ok");
}

static bool read_proc_nonempty(const char *path, char *buf, size_t cap, int *err_out) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        *err_out = errno;
        return false;
    }
    ssize_t n = read(fd, buf, cap - 1);
    int e = errno;
    close(fd);
    if (n <= 0) {
        *err_out = (n < 0) ? e : EIO;
        return false;
    }
    buf[n] = '\0';
    return true;
}

static void append_note(char *buf, size_t cap, size_t *len, const char *fmt, ...) {
    if (*len >= cap - 1) {
        return;
    }
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf + *len, cap - *len, fmt, ap);
    va_end(ap);
    if (n > 0) {
        if ((size_t)n >= cap - *len) {
            *len = cap - 1;
        } else {
            *len += (size_t)n;
        }
    }
}

/* 8) close_range_and_proc: close_range / fallback, CLOCK_BOOTTIME, /proc/self/{stat,maps,syscall}, pread64(/proc/self/mem), dbus, memfd. */
static void probe_close_range_and_proc(const char *tmpdir, struct probe_result *res) {
    (void)tmpdir;
    bool has_warn = false;
    char notes[256] = "";
    size_t notes_len = 0;

    /* A. SYS_close_range(3, ~0U, CLOSE_RANGE_CLOEXEC) with /proc/self/fd getdents64 fallback */
    int tfd = open("/dev/null", O_RDONLY);
    if (tfd < 0) {
        set_result(res, STATUS_FAIL, "open(/dev/null) failed: errno=%d", errno);
        return;
    }
    if (tfd < 3) {
        int dupfd = fcntl(tfd, F_DUPFD, 3);
        close(tfd);
        tfd = dupfd;
        if (tfd < 3) {
            set_result(res, STATUS_FAIL, "F_DUPFD >= 3 failed: errno=%d", errno);
            return;
        }
    }

    long cr = syscall(SYS_close_range, 3U, ~0U, CLOSE_RANGE_CLOEXEC);
    if (cr == 0) {
        int fdflags = fcntl(tfd, F_GETFD);
        if (fdflags < 0 || !(fdflags & FD_CLOEXEC)) {
            close(tfd);
            set_result(res, STATUS_FAIL, "close_range(CLOEXEC) returned 0 but FD_CLOEXEC not set on fd %d", tfd);
            return;
        }
    } else if (errno == ENOSYS) {
        int pfd = open("/proc/self/fd", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (pfd < 0) {
            int e = errno;
            close(tfd);
            set_result(res, STATUS_FAIL, "close_range=ENOSYS and /proc/self/fd fallback failed: errno=%d", e);
            return;
        }
        char target_name[32];
        snprintf(target_name, sizeof(target_name), "%d", tfd);
        bool found_tfd = false;
        uint8_t dbuf[4096];
        for (;;) {
            long nread = syscall(SYS_getdents64, pfd, dbuf, sizeof(dbuf));
            if (nread <= 0) {
                break;
            }
            long bpos = 0;
            while (bpos < nread) {
                uint16_t reclen = 0;
                memcpy(&reclen, dbuf + bpos + 16, sizeof(reclen));
                const char *name = (const char *)(dbuf + bpos + 19);
                if (reclen == 0) break;
                if (strcmp(name, target_name) == 0) found_tfd = true;
                bpos += reclen;
            }
        }
        close(pfd);
        if (!found_tfd) {
            close(tfd);
            set_result(res, STATUS_FAIL, "close_range=ENOSYS and /proc/self/fd getdents64 missed fd %d", tfd);
            return;
        }
        has_warn = true;
        append_note(notes, sizeof(notes), &notes_len, "close_range=ENOSYS(fd-fallback-ok); ");
    } else {
        int e = errno;
        close(tfd);
        set_result(res, STATUS_FAIL, "SYS_close_range failed: errno=%d (%s)", e, strerror(e));
        return;
    }
    close(tfd);

    /* B. clock_gettime(CLOCK_BOOTTIME) */
    struct timespec bt;
    if (clock_gettime(CLOCK_BOOTTIME, &bt) != 0 || bt.tv_sec < 0 || bt.tv_nsec < 0 || bt.tv_nsec >= 1000000000L) {
        set_result(res, STATUS_FAIL, "clock_gettime(CLOCK_BOOTTIME) failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }

    /* C. /proc/self/{stat,maps,syscall} */
    char pbuf[256];
    int perr = 0;
    if (!read_proc_nonempty("/proc/self/stat", pbuf, sizeof(pbuf), &perr)) {
        set_result(res, STATUS_FAIL, "read /proc/self/stat failed: errno=%d (%s)", perr, strerror(perr));
        return;
    }
    if (!read_proc_nonempty("/proc/self/maps", pbuf, sizeof(pbuf), &perr)) {
        set_result(res, STATUS_FAIL, "read /proc/self/maps failed: errno=%d (%s)", perr, strerror(perr));
        return;
    }
    if (!read_proc_nonempty("/proc/self/syscall", pbuf, sizeof(pbuf), &perr)) {
        set_result(res, STATUS_FAIL, "read /proc/self/syscall failed: errno=%d (%s)", perr, strerror(perr));
        return;
    }

    /* D. pread64("/proc/self/mem") */
    volatile uint64_t magic = 0x5A3C96E1F0B2487DULL;
    uint64_t readback = 0;
    int mfd_proc = open("/proc/self/mem", O_RDONLY | O_CLOEXEC);
    if (mfd_proc < 0) {
        set_result(res, STATUS_FAIL, "open(/proc/self/mem) failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }
    ssize_t pr = (ssize_t)syscall(SYS_pread64, mfd_proc, &readback, sizeof(readback),
                                  (off_t)(uintptr_t)&magic);
    int pre = errno;
    close(mfd_proc);
    if (pr != (ssize_t)sizeof(readback) || readback != magic) {
        set_result(res, STATUS_FAIL, "pread64(/proc/self/mem) failed: pr=%zd errno=%d val=0x%" PRIx64,
                   pr, pre, readback);
        return;
    }

    /* E. /run/dbus/system_bus_socket absence check */
    struct stat dst;
    memset(&dst, 0, sizeof(dst));
    if (lstat("/run/dbus/system_bus_socket", &dst) == 0) {
        has_warn = true;
        append_note(notes, sizeof(notes), &notes_len, "dbus_socket=present; ");
    } else if (errno != ENOENT && errno != ENOTDIR) {
        has_warn = true;
        append_note(notes, sizeof(notes), &notes_len, "dbus_socket=errno:%d; ", errno);
    }

    /* F. memfd_create + F_ADD_SEALS */
    int memfd = (int)syscall(SYS_memfd_create, "omp_probe", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    if (memfd < 0) {
        if (errno == ENOSYS) {
            has_warn = true;
            append_note(notes, sizeof(notes), &notes_len, "memfd_create=ENOSYS; ");
        } else {
            set_result(res, STATUS_FAIL, "memfd_create failed: errno=%d (%s)", errno, strerror(errno));
            return;
        }
    } else {
        int seals_req = F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_WRITE;
        if (write_all(memfd, "seal", 4) != 0) {
            int e = errno;
            close(memfd);
            set_result(res, STATUS_FAIL, "memfd write failed: errno=%d (%s)", e, strerror(e));
            return;
        }
        if (fcntl(memfd, F_ADD_SEALS, seals_req) != 0) {
            int e = errno;
            close(memfd);
            if (e == ENOSYS || e == EINVAL) {
                has_warn = true;
                append_note(notes, sizeof(notes), &notes_len, "F_ADD_SEALS=errno:%d; ", e);
            } else {
                set_result(res, STATUS_FAIL, "fcntl(F_ADD_SEALS) failed: errno=%d (%s)", e, strerror(e));
                return;
            }
        } else {
            int got_seals = fcntl(memfd, F_GET_SEALS);
            if (got_seals < 0 || (got_seals & seals_req) != seals_req) {
                close(memfd);
                set_result(res, STATUS_FAIL, "F_GET_SEALS mismatch: got=0x%x exp=0x%x", got_seals, seals_req);
                return;
            }
            /* Verify sealed memfd rejects further writes with EPERM. */
            ssize_t wr = write(memfd, "x", 1);
            int we = errno;
            close(memfd);
            if (wr >= 0 || we != EPERM) {
                set_result(res, STATUS_FAIL, "sealed memfd write expected EPERM, got wr=%zd errno=%d", wr, we);
                return;
            }
        }
    }

    if (has_warn) {
        set_result(res, STATUS_WARN, "%sCLOCK_BOOTTIME+proc+pread64(mem) ok", notes);
        return;
    }
    set_result(res, STATUS_PASS, "close_range + CLOCK_BOOTTIME + /proc/self/* + pread64(mem) + no-dbus + memfd_seals ok");
}

/* 9) sqlite_wal_mmap_pattern: MAP_SHARED -shm coherence/persistence + byte-range OFD non-blocking & blocking locks. */
static void probe_sqlite_wal_mmap_pattern(const char *tmpdir, struct probe_result *res) {
    char shm_path[PATH_MAX];
    if (make_path(shm_path, sizeof(shm_path), tmpdir, "wal.db-shm") != 0) {
        set_result(res, STATUS_FAIL, "path error");
        return;
    }

    const size_t shm_size = 32768;
    int fd = open(shm_path, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0) {
        set_result(res, STATUS_FAIL, "open(-shm) failed: errno=%d (%s)", errno, strerror(errno));
        return;
    }
    if (ftruncate(fd, (off_t)shm_size) != 0) {
        int e = errno;
        close(fd);
        set_result(res, STATUS_FAIL, "ftruncate(-shm) failed: errno=%d (%s)", e, strerror(e));
        return;
    }

    void *map = mmap(NULL, shm_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        int e = errno;
        close(fd);
        set_result(res, STATUS_FAIL, "mmap(MAP_SHARED) failed: errno=%d (%s)", e, strerror(e));
        return;
    }

    volatile uint32_t *hdr = (volatile uint32_t *)map;
    hdr[0] = 0x377f0682U;
    hdr[1] = 3007000U;
    hdr[2] = 0U;
    hdr[3] = 0U;

    /* Lock SQLite WAL_WRITE_LOCK byte offset 120, length 1. */
    struct flock fl;
    memset(&fl, 0, sizeof(fl));
    fl.l_type = F_WRLCK;
    fl.l_whence = SEEK_SET;
    fl.l_start = 120;
    fl.l_len = 1;
    fl.l_pid = 0;
    if (fcntl(fd, F_OFD_SETLK, &fl) != 0) {
        int e = errno;
        munmap(map, shm_size);
        close(fd);
        set_result(res, STATUS_FAIL, "parent F_OFD_SETLK(120,1) failed: errno=%d (%s)", e, strerror(e));
        return;
    }

    int p2c[2];
    if (pipe(p2c) != 0) {
        int e = errno;
        munmap(map, shm_size);
        close(fd);
        set_result(res, STATUS_FAIL, "pipe failed: errno=%d (%s)", e, strerror(e));
        return;
    }

    pid_t pid = fork();
    if (pid < 0) {
        int e = errno;
        close(p2c[0]);
        close(p2c[1]);
        munmap(map, shm_size);
        close(fd);
        set_result(res, STATUS_FAIL, "fork failed: errno=%d (%s)", e, strerror(e));
        return;
    }
    if (pid == 0) {
        alarm(5);
        close(p2c[0]);
        munmap(map, shm_size);
        close(fd);

        int cfd = open(shm_path, O_RDWR | O_CLOEXEC);
        if (cfd < 0) _exit(20);
        void *cmap = mmap(NULL, shm_size, PROT_READ | PROT_WRITE, MAP_SHARED, cfd, 0);
        if (cmap == MAP_FAILED) _exit(21);
        volatile uint32_t *chdr = (volatile uint32_t *)cmap;
        if (chdr[0] != 0x377f0682U || chdr[1] != 3007000U) _exit(22);

        /* Byte 120 must contend with parent. */
        struct flock lk;
        memset(&lk, 0, sizeof(lk));
        lk.l_type = F_WRLCK;
        lk.l_whence = SEEK_SET;
        lk.l_start = 120;
        lk.l_len = 1;
        lk.l_pid = 0;
        if (fcntl(cfd, F_OFD_SETLK, &lk) == 0 || (errno != EAGAIN && errno != EACCES)) {
            _exit(23);
        }

        /* Non-overlapping byte 121 must succeed. */
        lk.l_start = 121;
        if (fcntl(cfd, F_OFD_SETLK, &lk) != 0) _exit(24);
        chdr[2] = 0xCAFEBABEU;
        lk.l_type = F_UNLCK;
        (void)fcntl(cfd, F_OFD_SETLK, &lk);

        /* Tell parent we are entering blocking F_OFD_SETLKW on byte 120. */
        char sig = 'R';
        if (write(p2c[1], &sig, 1) != 1) _exit(25);
        close(p2c[1]);

        lk.l_type = F_WRLCK;
        lk.l_start = 120;
        if (fcntl(cfd, F_OFD_SETLKW, &lk) != 0) _exit(26);
        chdr[3] = 0xDEADBEEFU;
        lk.l_type = F_UNLCK;
        (void)fcntl(cfd, F_OFD_SETLK, &lk);
        munmap(cmap, shm_size);
        close(cfd);
        _exit(0);
    }

    close(p2c[1]);
    char sig = 0;
    ssize_t rn = read(p2c[0], &sig, 1);
    close(p2c[0]);

    if (rn == 1) {
        /* Give child a moment to block in F_OFD_SETLKW, then release byte 120. */
        struct timespec ts = { 0, 20 * 1000 * 1000 };
        nanosleep(&ts, NULL);
    }
    bool saw_mid = (hdr[2] == 0xCAFEBABEU);
    fl.l_type = F_UNLCK;
    (void)fcntl(fd, F_OFD_SETLK, &fl);

    int status = 0;
    int wrc = waitpid_retry(pid, &status);
    uint32_t final_v3 = hdr[3];
    (void)msync(map, shm_size, MS_SYNC);
    munmap(map, shm_size);

    uint32_t disk_hdr[4] = {0, 0, 0, 0};
    ssize_t pr = pread(fd, disk_hdr, sizeof(disk_hdr), 0);
    close(fd);

    if (wrc != 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        set_result(res, STATUS_FAIL, "child WAL -shm lock/mmap check failed: wrc=%d status=0x%x code=%d",
                   wrc, status, WIFEXITED(status) ? WEXITSTATUS(status) : -1);
        return;
    }
    if (!saw_mid || final_v3 != 0xDEADBEEFU) {
        set_result(res, STATUS_FAIL, "MAP_SHARED visibility failed: saw_mid=%d final_v3=0x%08x",
                   (int)saw_mid, final_v3);
        return;
    }
    if (pr != (ssize_t)sizeof(disk_hdr) || disk_hdr[0] != 0x377f0682U ||
        disk_hdr[2] != 0xCAFEBABEU || disk_hdr[3] != 0xDEADBEEFU) {
        set_result(res, STATUS_FAIL, "MAP_SHARED persistence mismatch: pr=%zd hdr=[%08x,%08x,%08x]",
                   pr, disk_hdr[0], disk_hdr[2], disk_hdr[3]);
        return;
    }

    set_result(res, STATUS_PASS, "MAP_SHARED coherence/persistence + OFD byte-range SETLK/SETLKW ok");
}

struct probe_entry {
    const char *name;
    void (*fn)(const char *tmpdir, struct probe_result *res);
};

static const struct probe_entry kProbes[] = {
    { "ofd_lock", probe_ofd_lock },
    { "abstract_unix_dgram", probe_abstract_unix_dgram },
    { "unix_stream_peercred", probe_unix_stream_peercred },
    { "linkat_eexist", probe_linkat_eexist },
    { "waitid_wnowait", probe_waitid_wnowait },
    { "pidfd_ops", probe_pidfd_ops },
    { "statx_fstatat_getdents", probe_statx_fstatat_getdents },
    { "close_range_and_proc", probe_close_range_and_proc },
    { "sqlite_wal_mmap_pattern", probe_sqlite_wal_mmap_pattern },
};

static enum probe_status run_one(const struct probe_entry *entry) {
    char tmpdir[PATH_MAX];
    struct probe_result res;
    memset(&res, 0, sizeof(res));

    if (create_probe_tmpdir(tmpdir, sizeof(tmpdir)) != 0) {
        set_result(&res, STATUS_FAIL, "mkdtemp failed: errno=%d (%s)", errno, strerror(errno));
    } else {
        entry->fn(tmpdir, &res);
        (void)rm_rf(tmpdir);
    }

    printf("@@OMP_TEST|RESULT|01-syscall-gates|%s|%s|%s\n",
           entry->name, status_str(res.status), res.detail);
    fflush(stdout);
    return res.status;
}

static void usage(const char *argv0) {
    fprintf(stderr, "Usage: %s [--all | --list | <case>]\n", argv0);
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    if (argc != 2) {
        usage(argv[0]);
        return 2;
    }

    const size_t n_probes = sizeof(kProbes) / sizeof(kProbes[0]);
    if (strcmp(argv[1], "--list") == 0) {
        for (size_t i = 0; i < n_probes; ++i) {
            puts(kProbes[i].name);
        }
        return 0;
    }

    if (strcmp(argv[1], "--all") == 0) {
        bool any_fail = false;
        for (size_t i = 0; i < n_probes; ++i) {
            if (run_one(&kProbes[i]) == STATUS_FAIL) {
                any_fail = true;
            }
        }
        return any_fail ? 1 : 0;
    }

    for (size_t i = 0; i < n_probes; ++i) {
        if (strcmp(argv[1], kProbes[i].name) == 0) {
            return (run_one(&kProbes[i]) == STATUS_FAIL) ? 1 : 0;
        }
    }

    fprintf(stderr, "Unknown probe case: %s\n", argv[1]);
    usage(argv[0]);
    return 2;
}
