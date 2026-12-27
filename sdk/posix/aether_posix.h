#ifndef AETHER_POSIX_H
#define AETHER_POSIX_H
/* AetherOS x86-64 POSIX subset. Linux syscall numbers, int 0x81 entry.
   Raw calls return negative errno. This is not the Linux syscall ABI. */
static inline long aether_syscall3(long n, long a, long b, long c) {
    long result;
    __asm__ volatile ("int $0x81" : "=a"(result)
        : "a"(n), "D"(a), "S"(b), "d"(c) : "memory", "cc");
    return result;
}
static inline long aether_read(int fd, void *buf, unsigned long n) {
    return aether_syscall3(0, fd, (long)buf, n);
}
static inline long aether_write(int fd, const void *buf, unsigned long n) {
    return aether_syscall3(1, fd, (long)buf, n);
}
static inline long aether_open(const char *path, int flags, unsigned mode) {
    return aether_syscall3(2, (long)path, flags, mode);
}
static inline long aether_close(int fd) { return aether_syscall3(3, fd, 0, 0); }
static inline long aether_lseek(int fd, long offset, int whence) {
    return aether_syscall3(8, fd, offset, whence);
}
static inline long aether_mkdir(const char *path, unsigned mode) {
    return aether_syscall3(83, (long)path, mode, 0);
}
static inline long aether_unlink(const char *path) { return aether_syscall3(87, (long)path, 0, 0); }
static inline long aether_rmdir(const char *path) { return aether_syscall3(84, (long)path, 0, 0); }
static inline long aether_rename(const char *oldpath, const char *newpath) {
    return aether_syscall3(82, (long)oldpath, (long)newpath, 0);
}
static inline long aether_getpid(void) { return aether_syscall3(39, 0, 0, 0); }
static inline long aether_sched_yield(void) { return aether_syscall3(24, 0, 0, 0); }
static inline long aether_clock_gettime(int clock_id, void *timespec) {
    return aether_syscall3(228, clock_id, (long)timespec, 0);
}
__attribute__((noreturn)) static inline void aether_exit(int status) {
    aether_syscall3(60, status, 0, 0);
    __builtin_unreachable();
}
#endif
