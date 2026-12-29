#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

// Standard POSIX daemon hygiene: ignore SIGPIPE so writing to a peer-closed
// TCP socket (P2P failover, client disconnect, curl timeout) returns EPIPE
// instead of terminating the validator or RPC server with signal 13.
__attribute__((constructor))
static void aionland_ignore_sigpipe(void) {
    signal(SIGPIPE, SIG_IGN);
}

// =========================================================================
// M5 Fail-Closed POSIX flock(2) Home Directory Lock (scalar int64_t C ABI)
// =========================================================================
// - Opens with O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW (NO O_TRUNC so a
//   losing contender never clobbers the active holder's PID).
// - Fails on EVERY flock(2) error (-2 on EWOULDBLOCK/EAGAIN, -1 otherwise).
// - Writes holder PID + fsyncs ONLY AFTER LOCK_EX | LOCK_NB succeeds.
// - Never unlinks the lock file (prevents lock-inode split races).

static pthread_mutex_t g_lock_path_mu = PTHREAD_MUTEX_INITIALIZER;
static char g_lock_path_buf[4096];
static size_t g_lock_path_len = 0;

int64_t aion_flock_path_reset(void) {
    pthread_mutex_lock(&g_lock_path_mu);
    g_lock_path_len = 0;
    g_lock_path_buf[0] = '\0';
    pthread_mutex_unlock(&g_lock_path_mu);
    return 0;
}

int64_t aion_flock_path_push(int64_t b) {
    pthread_mutex_lock(&g_lock_path_mu);
    int64_t rc = 0;
    if (b <= 0 || b > 255 || g_lock_path_len + 1 >= sizeof(g_lock_path_buf)) {
        rc = -1;
    } else {
        g_lock_path_buf[g_lock_path_len++] = (char)b;
        g_lock_path_buf[g_lock_path_len] = '\0';
    }
    pthread_mutex_unlock(&g_lock_path_mu);
    return rc;
}

int64_t aion_flock_acquire_buf(void) {
    char path[4096];
    pthread_mutex_lock(&g_lock_path_mu);
    if (g_lock_path_len == 0 || g_lock_path_len >= sizeof(path)) {
        pthread_mutex_unlock(&g_lock_path_mu);
        return -1;
    }
    memcpy(path, g_lock_path_buf, g_lock_path_len + 1);
    pthread_mutex_unlock(&g_lock_path_mu);

    int flags = O_CREAT | O_RDWR | O_CLOEXEC;
#ifdef O_NOFOLLOW
    flags |= O_NOFOLLOW;
#endif
    int fd = open(path, flags, 0600);
    if (fd < 0) {
        return -1;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        int err = errno;
        close(fd);
        if (err == EWOULDBLOCK || err == EAGAIN) {
            return -2;
        }
        return -1;
    }
    // Only truncate & write PID AFTER holding the exclusive kernel lock!
    if (ftruncate(fd, 0) == 0 && lseek(fd, 0, SEEK_SET) == 0) {
        char pidbuf[64];
        int n = snprintf(pidbuf, sizeof(pidbuf), "pid=%ld\n", (long)getpid());
        if (n > 0) {
            ssize_t _w = write(fd, pidbuf, (size_t)n);
            (void)_w;
            (void)fsync(fd);
        }
    }
    return (int64_t)fd;
}

int64_t aion_flock_release_fd(int64_t fd) {
    if (fd >= 0) {
        close((int)fd);
    }
    return 0;
}

// Enforce owner-only 0600 permissions on private key files using the same scalar path buffer.
int64_t aion_chmod_0600_buf(void) {
    char path[4096];
    pthread_mutex_lock(&g_lock_path_mu);
    if (g_lock_path_len == 0 || g_lock_path_len >= sizeof(path)) {
        pthread_mutex_unlock(&g_lock_path_mu);
        return -1;
    }
    memcpy(path, g_lock_path_buf, g_lock_path_len + 1);
    pthread_mutex_unlock(&g_lock_path_mu);
    return (chmod(path, 0600) == 0) ? 0 : -1;
}

// Set process umask (e.g. 0077 == 63) around private key creation so key files are never
// momentarily group/world-readable even before chmod(0600).
int64_t aion_set_umask(int64_t m) {
    return (int64_t)umask((mode_t)m);
}
