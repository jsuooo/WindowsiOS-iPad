#include "../core/machine.h"
#include "disk.h"

#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

int hv_disk_open(HvDisk *d, const char *path, uint64_t offset, int readonly) {
    d->fd = open(path, readonly ? O_RDONLY : O_RDWR);
    if (d->fd < 0) return -1;
    struct stat st;
    if (fstat(d->fd, &st) != 0 || (uint64_t)st.st_size < offset) {
        close(d->fd);
        d->fd = -1;
        return -1;
    }
    d->offset = offset;
    d->size = (uint64_t)st.st_size - offset;
    d->readonly = readonly;
    return 0;
}

void hv_disk_close(HvDisk *d) {
    if (d->fd >= 0) close(d->fd);
    d->fd = -1;
}

int hv_disk_read(HvDisk *d, uint64_t off, void *buf, uint64_t len) {
    if (off > d->size || len > d->size - off) return -1;
    uint8_t *p = buf;
    while (len) {
        ssize_t n = pread(d->fd, p, len, (off_t)(d->offset + off));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n;
        off += (uint64_t)n;
        len -= (uint64_t)n;
    }
    return 0;
}

static int disk_vector(HvDisk *d, uint64_t off, struct iovec *spans, int count, int writing) {
    if ((writing && d->readonly) || off > d->size || count < 1) return -1;
    uint64_t left = d->size - off;
    for (int i = 0; i < count; i++) {
        if (!spans[i].iov_len || spans[i].iov_len > left) return -1;
        left -= spans[i].iov_len;
    }
    size_t skip = 0;
    while (count > 1) {
        struct iovec first = spans[0];
        spans[0].iov_base = (uint8_t *)first.iov_base + skip;
        spans[0].iov_len = first.iov_len - skip;
        off_t position = (off_t)(d->offset + off);
        ssize_t n = writing ? pwritev(d->fd, spans, count, position)
                            : preadv(d->fd, spans, count, position);
        spans[0] = first;
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        off += (uint64_t)n;
        skip += (size_t)n;
        while (count && skip >= spans[0].iov_len) {
            skip -= spans[0].iov_len;
            spans++;
            count--;
        }
    }
    if (!count) return 0;
    uint8_t *base = (uint8_t *)spans[0].iov_base + skip;
    size_t remaining = spans[0].iov_len - skip;
    return writing ? hv_disk_write(d, off, base, remaining) : hv_disk_read(d, off, base, remaining);
}

int hv_disk_readv(HvDisk *d, uint64_t off, struct iovec *spans, int count) {
    return disk_vector(d, off, spans, count, 0);
}

int hv_disk_writev(HvDisk *d, uint64_t off, struct iovec *spans, int count) {
    return disk_vector(d, off, spans, count, 1);
}

int hv_disk_write(HvDisk *d, uint64_t off, const void *buf, uint64_t len) {
    if (d->readonly || off > d->size || len > d->size - off) return -1;
    const uint8_t *p = buf;
    while (len) {
        ssize_t n = pwrite(d->fd, p, len, (off_t)(d->offset + off));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n;
        off += (uint64_t)n;
        len -= (uint64_t)n;
    }
    return 0;
}

/* HV_FLUSH: 0 fsync; 1 nothing here, what was written is safe in the host's cache as long as the
   host runs; 2 fcntl(F_BARRIERFSYNC). */
int hv_disk_flush(HvDisk *d) {
    if (d->readonly) return 0;
    switch (hv_knob[HV_K_FLUSH]) {
    case 1: return 0;
    case 2: return fcntl(d->fd, F_BARRIERFSYNC) == -1 ? -1 : 0;
    default: return fsync(d->fd);
    }
}

int hv_disk_sync(HvDisk *d) {
    if (d->fd < 0 || d->readonly) return 0;
    return fsync(d->fd);
}
