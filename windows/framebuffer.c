/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "framebuffer.h"
#include <string.h>

int win_frame_valid(const WinRamfb *f, uint64_t base, uint64_t size) {
    if (!f || !f->width || !f->height || f->width > 4096 || f->height > 4096 ||
        (f->fourcc != WIN_RAMFB_XRGB && f->fourcc != WIN_RAMFB_XBGR) ||
        f->stride < (uint64_t)f->width * 4 || f->stride > 65536 || f->addr < base)
        return 0;
    uint64_t offset = f->addr - base,
             bytes = (uint64_t)f->stride * (f->height - 1) + (uint64_t)f->width * 4;
    return offset <= size && bytes <= size - offset && offset <= SIZE_MAX && bytes <= SIZE_MAX - offset;
}

int win_frame_blit_rect(const WinRamfb *f, WinFrameRect rect, const void *ram, uint64_t base,
                        uint64_t size, void *dst, size_t capacity, size_t row_bytes) {
    if (!ram || !dst || !win_frame_valid(f, base, size))
        return 0;
    if (!rect.width || !rect.height || rect.x >= f->width || rect.width > f->width - rect.x ||
        rect.y >= f->height || rect.height > f->height - rect.y ||
        row_bytes < (size_t)f->width * 4 || row_bytes > SIZE_MAX / f->height ||
        capacity < row_bytes * f->height)
        return 0;
    size_t packed = (size_t)rect.width * 4;
    size_t x = (size_t)rect.x * 4;
    const uint8_t *src = (const uint8_t *)ram + (size_t)(f->addr - base) +
                         (size_t)rect.y * f->stride + x;
    uint8_t *target = (uint8_t *)dst + (size_t)rect.y * row_bytes + x;
    if (row_bytes == packed && f->stride == packed)
        memcpy(target, src, packed * rect.height);
    else
        for (uint32_t y = 0; y < rect.height; y++)
            memcpy(target + (size_t)y * row_bytes, src + (size_t)y * f->stride, packed);
    return 1;
}

int win_frame_blit(const WinRamfb *f, const void *ram, uint64_t base, uint64_t size, void *dst,
                   size_t capacity, size_t row_bytes) {
    if (!f) return 0;
    WinFrameRect full = {.width = f->width, .height = f->height};
    return win_frame_blit_rect(f, full, ram, base, size, dst, capacity, row_bytes);
}
