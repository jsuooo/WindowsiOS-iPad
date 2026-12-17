/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef HENGE_VIRTIO_GPU_H
#define HENGE_VIRTIO_GPU_H
#include "../windows/framebuffer.h"
#include "../windows/gpu_backend.h"
#include "virtio.h"
#define HV_GPU_HOSTMEM_SIZE (UINT64_C(4) << 30)
typedef struct HvVirtioGpu HvVirtioGpu;
typedef struct HvVirtioGpuStats {
    uint64_t control_requests, control_errors, scanout_revision;
    uint32_t device_status, last_command, last_failed_command, last_error, scanout;
    unsigned pending_fences;
    int scanout_ready;
} HvVirtioGpuStats;
/* Takes ownership of backend on success. Call/poll/capture under dev_mu. */
HvVirtioGpu *hv_virtio_gpu_create(HvMachine *, HvPcie *, WinGpuBackend *);
/* Check and drain device work on CPU 0 with the device lock held. */
int hv_virtio_gpu_has_work(HvVirtioGpu *);
void hv_virtio_gpu_poll(HvVirtioGpu *);
void hv_virtio_gpu_reset(HvVirtioGpu *);
void hv_virtio_gpu_destroy(HvVirtioGpu *);
void hv_virtio_gpu_poll_metal(HvVirtioGpu *);
void hv_virtio_gpu_destroy_metal(HvVirtioGpu *);
int hv_virtio_gpu_frame_info(HvVirtioGpu *, WinRamfb *);
/* Read under the device lock. Pending fences do not advance the scanout revision. */
void hv_virtio_gpu_revisions(const HvVirtioGpu *, uint64_t *scanout, uint64_t *cursor);
void hv_virtio_gpu_get_stats(const HvVirtioGpu *, HvVirtioGpuStats *);
int hv_virtio_gpu_frame_blit(HvVirtioGpu *, const WinRamfb *, void *, size_t, size_t);
/* Update an existing copy of this frame. Zero previous_revision or changing
 * frame identity forces a full upload. Call under the device lock. */
int hv_virtio_gpu_frame_update(HvVirtioGpu *, const WinRamfb *, uint64_t previous_frame,
                               uint64_t previous_revision, void *, size_t, size_t);
/* Borrowed until scanout changes or destruction; retain before unlocking. */
void *hv_virtio_gpu_metal_texture(HvVirtioGpu *, const WinRamfb *);
uint64_t hv_virtio_gpu_cursor_image_revision(const HvVirtioGpu *);
/* BGRA 64x64 cursor, and x/y/hot_x/hot_y in guest pixels. Pass NULL to omit pixels. */
int hv_virtio_gpu_cursor(HvVirtioGpu *, void *, size_t, int32_t position[4]);
#endif
