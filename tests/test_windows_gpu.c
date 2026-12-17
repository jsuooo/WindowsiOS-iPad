/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "virtio_gpu.h"
#include "winvirt.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static HvMachine machine;
static HvCpu cpus[2];
__thread HvCpu *hv_self;
static atomic_uint wake_notifications;
static uint8_t ram[1u << 20];
static int irq_level, dma_writes;
typedef struct {
    uint64_t base, size;
    void *cookie;
    uint64_t (*read)(void *, uint64_t, unsigned);
    void (*write)(void *, uint64_t, uint64_t, unsigned);
} Window;
static Window windows[8];
static unsigned nwindow;
void hv_machine_wake(HvMachine *m) {
    assert(m == &machine);
    atomic_fetch_add(&wake_notifications, 1);
}
void *hv_phys_ptr(HvMachine *m, uint64_t pa, uint64_t bytes) {
    (void)m;
    if (pa < WINVIRT_RAM_PA || pa - WINVIRT_RAM_PA > sizeof ram ||
        bytes > sizeof ram - (pa - WINVIRT_RAM_PA))
        return NULL;
    return ram + (size_t)(pa - WINVIRT_RAM_PA);
}
void hv_dma_written(HvMachine *m, uint64_t pa, uint64_t bytes) {
    (void)m;
    assert(hv_phys_ptr(m, pa, bytes));
    dma_writes++;
}
int hv_machine_add_mmio(HvMachine *m, uint64_t base, uint64_t size, void *cookie,
                        uint64_t (*read)(void *, uint64_t, unsigned),
                        void (*write)(void *, uint64_t, uint64_t, unsigned), const char *name) {
    (void)m;
    (void)name;
    assert(nwindow < 8);
    windows[nwindow++] = (Window){base, size, cookie, read, write};
    return 0;
}
void hv_gicv3_set_irq(HvGic *g, int id, int level) {
    (void)g;
    assert(id >= WINVIRT_INTID_PCIE && id < WINVIRT_INTID_PCIE + 8);
    irq_level = level;
}
void hv_gicv3_its_msi(HvGicIts *its, uint32_t devid, uint32_t eventid) {
    (void)its;
    (void)devid;
    (void)eventid;
    assert(!"unexpected MSI in the INTx test");
}
void hv_gicv3_pend(HvGic *g, int id) {
    (void)g;
    (void)id;
    assert(!"unexpected MSI doorbell in the INTx test");
}
static uint32_t r32(const void *p) {
    uint32_t x;
    memcpy(&x, p, 4);
    return x;
}
static void w32(void *p, uint32_t x) { memcpy(p, &x, 4); }
static void w64(void *p, uint64_t x) { memcpy(p, &x, 8); }
static uint16_t used(unsigned qi) {
    uint16_t x;
    memcpy(&x, ram + 0x3002 + qi * 0x400, 2);
    return x;
}
typedef struct {
    WinGpuFenceDone done;
    void *cookie;
    uint8_t *blob[32];
    uint64_t size[32];
    uint32_t ctx, ring;
    uint64_t token;
    unsigned submitted, unrefs, resets, destroyed, released;
    unsigned readbacks, polls, texture_requests;
    int delayed, force_readback;
} Fake;
static Fake fake;
static void caps(void *p, uint32_t id, uint32_t version, void *out) {
    (void)p;
    assert((id == 7 || id == 2) && version == 0);
    memset(out, 0, 60);
    w32(out, 1);
    w32((uint8_t *)out + 4, 2);
}
static void set_fence(void *p, WinGpuFenceDone cb, void *cookie) {
    Fake *f = p;
    f->done = cb;
    f->cookie = cookie;
}
static int ctx_create(void *p, uint32_t ctx, uint32_t flags, const char *name, uint32_t n) {
    (void)p;
    assert(((ctx == 3 && flags == 7) || (ctx == 4 && flags == 2)) && n == 4 &&
           !memcmp(name, "test", 4));
    return 0;
}
static void ctx_destroy(void *p, uint32_t ctx) {
    (void)p;
    assert(ctx == 3 || ctx == 4);
}
static int blob_create(void *p, uint32_t id, uint32_t ctx, uint32_t mem, uint32_t flags, uint64_t blob,
                       uint64_t size, const struct iovec *iov, uint32_t count) {
    Fake *f = p;
    (void)blob;
    (void)iov;
    assert(id < 32 && ctx == 3 && mem == 2 && flags == 1 && count == 0 && !f->blob[id]);
    f->blob[id] = calloc(1, (size_t)size);
    f->size[id] = size;
    return f->blob[id] ? 0 : -1;
}
static void unref(void *p, uint32_t id) {
    Fake *f = p;
    assert(id < 32 && f->blob[id]);
    free(f->blob[id]);
    f->blob[id] = NULL;
    f->unrefs++;
}
static int resource_create(void *p, const uint32_t *d) {
    Fake *f = p;
    assert(d[0] == 10 && d[1] == 2 && d[2] == 1 && d[4] == 64 && d[5] == 64);
    f->size[10] = 64 * 64 * 4;
    f->blob[10] = malloc(64 * 64 * 4);
    memset(f->blob[10], 0x88, 64 * 64 * 4);
    return 0;
}
static int attach(void *p, uint32_t id, struct iovec *iov, uint32_t n) {
    (void)p;
    (void)id;
    (void)iov;
    (void)n;
    return 0;
}
static void detach(void *p, uint32_t id) {
    (void)p;
    (void)id;
}
static void ctx_resource(void *p, uint32_t ctx, uint32_t id, int attach_it) {
    (void)p;
    (void)id;
    (void)attach_it;
    assert(ctx == 3 || ctx == 4);
}
static int submit(void *p, uint32_t ctx, void *data, uint32_t n) {
    Fake *f = p;
    assert(ctx == 3 && n == 8 && r32(data) == 0x12345678);
    f->submitted++;
    return 0;
}
static int fence(void *p, uint32_t ctx, uint32_t ring, uint64_t token) {
    Fake *f = p;
    f->ctx = ctx;
    f->ring = ring;
    f->token = token;
    if (!f->delayed)
        f->done(f->cookie, ctx, ring, token);
    return 0;
}
static int map(void *p, uint32_t id, void **address, uint64_t *size, uint32_t *info) {
    Fake *f = p;
    *address = f->blob[id];
    *size = f->size[id];
    *info = 1;
    return *address ? 0 : -1;
}
static void unmap(void *p, uint32_t id) {
    (void)p;
    (void)id;
}
static int transfer(void *p, uint32_t id, uint32_t ctx, int read, uint32_t level, uint32_t stride,
                    uint32_t layer, WinGpuBox *box, uint64_t off) {
    (void)p;
    (void)id;
    (void)ctx;
    (void)read;
    (void)level;
    (void)stride;
    (void)layer;
    (void)box;
    (void)off;
    return 0;
}
static void *texture(void *p, uint32_t id, uint32_t w, uint32_t h, uint32_t fmt, uint32_t stride,
                     uint32_t off) {
    Fake *f = p;
    assert((id == 8 || id == 10) && fmt == 1 && stride == 256);
    f->texture_requests++;
    if (id == 8 && w == 32 && h == 32 && off == 2 * stride + 3 * 4)
        return NULL; /* An unaligned crop uses the mapped resource. */
    assert(w == 64 && h == 64 && off == 0);
    return f->force_readback ? NULL : f;
}
static int readback(void *p, uint32_t id, uint32_t w, uint32_t h, uint32_t stride, void *dst) {
    Fake *f = p;
    assert(id == 10 && w == 64 && h == 64 && stride == 256);
    memcpy(dst, f->blob[id], 64 * 64 * 4);
    f->readbacks++;
    return 0;
}
static void release_texture(void *p, void *t) {
    Fake *f = p;
    assert(t == f);
    f->released++;
}
static void poll(void *p) { ((Fake *)p)->polls++; }
static void reset(void *p) { ((Fake *)p)->resets++; }
static void destroy(void *p) { ((Fake *)p)->destroyed++; }
static WinGpuBackend backend(void) {
    return (WinGpuBackend){.opaque = &fake,
                           .capset = 7,
                           .cap_version = 0,
                           .cap_size = 60,
                           .num_capsets = 2,
                           .capsets = {{7, 0, 60}, {2, 0, 60}},
                           .caps = caps,
                           .set_fence_callback = set_fence,
                           .context_create = ctx_create,
                           .context_destroy = ctx_destroy,
                           .blob_create = blob_create,
                           .resource_create = resource_create,
                           .resource_unref = unref,
                           .attach = attach,
                           .detach = detach,
                           .context_resource = ctx_resource,
                           .submit = submit,
                           .fence = fence,
                           .map = map,
                           .unmap = unmap,
                           .transfer = transfer,
                           .texture = texture,
                           .release_texture = release_texture,
                           .readback = readback,
                           .poll = poll,
                           .reset = reset,
                           .destroy = destroy};
}
static uint8_t request[1024];
static unsigned sequence[2];
static HvVirtio *v;
static uint8_t *reply(void) { return ram + 0x18000; }
static void begin(uint32_t op, uint32_t ctx) {
    memset(request, 0, sizeof request);
    w32(request, op);
    w32(request + 16, ctx);
}
static void queue_request(unsigned qi, unsigned bytes, unsigned writable) {
    unsigned seq = sequence[qi]++, head = (seq % 8) * 2;
    uint32_t src = 0x10000 + qi * 0x4000;
    memcpy(ram + src, request, bytes);
    memset(reply(), 0xa5, 4096);
    uint8_t *d = ram + 0x1000 + qi * 0x400 + 16 * head;
    memset(d, 0, 32);
    w64(d, WINVIRT_RAM_PA + src);
    w32(d + 8, bytes);
    d[12] = writable ? 1 : 0;
    d[14] = (uint8_t)(head + 1);
    if (writable) {
        w64(d + 16, WINVIRT_RAM_PA + 0x18000);
        w32(d + 24, writable);
        d[28] = 2;
    }
    uint8_t *a = ram + 0x2000 + qi * 0x400;
    uint16_t h = (uint16_t)head, idx = (uint16_t)(seq + 1);
    memcpy(a + 4 + (seq % 16) * 2, &h, 2);
    memcpy(a + 2, &idx, 2);
}
static void kick(unsigned qi) {
    v->pci.bar_write(&v->pci, 4, 0x3000 + qi * 4, qi, 2);
}
static void poll_device(HvVirtioGpu *g) {
    assert(hv_self == machine.cpu);
    if (hv_virtio_gpu_has_work(g))
        hv_virtio_gpu_poll(g);
}
static void send(HvVirtioGpu *g, unsigned qi, unsigned bytes, unsigned writable) {
    queue_request(qi, bytes, writable);
    kick(qi);
    poll_device(g);
}
static void ok(HvVirtioGpu *g, unsigned bytes) {
    send(g, 0, bytes, 4096);
    assert(r32(reply()) == 0x1100);
}
static void make_blob(HvVirtioGpu *g, unsigned id) {
    begin(0x10c, 3);
    w32(request + 24, id);
    w32(request + 28, 2);
    w32(request + 32, 1);
    w64(request + 40, id);
    w64(request + 48, 65536);
    ok(g, 56);
}
static void test_resource_index(HvVirtioGpu *g, Window *high) {
    const unsigned first_id = 0x10000, stride = 1025, count = 1021;
    clock_t start = clock();
    begin(0x101, 0);
    w32(request + 28, 1);
    w32(request + 32, 1);
    w32(request + 36, 1);
    for (unsigned i = 0; i < count; i++) {
        w32(request + 24, first_id + i * stride);
        ok(g, 40);
    }
    clock_t creation = clock() - start;

    const unsigned blobs[] = {21, 22, 23};
    const uint64_t offsets[] = {3 * 65536, 0, 65536};
    for (unsigned i = 0; i < 3; i++) {
        make_blob(g, blobs[i]);
        begin(0x208, 0);
        w32(request + 24, blobs[i]);
        w64(request + 32, offsets[i]);
        send(g, 0, 40, 4096);
        assert(r32(reply()) == 0x1106);
        high->write(high->cookie, offsets[i] + 4, blobs[i], 4);
    }
    unsigned reads = getenv("HV_BENCH_GPU") ? 300000 : 90;
    start = clock();
    for (unsigned i = 0; i < reads; i++) {
        unsigned j = i % 3;
        assert(high->read(high->cookie, offsets[j] + 4, 4) == blobs[j]);
    }
    clock_t elapsed = clock() - start;
    assert(!high->read(high->cookie, 2 * 65536, 4));
    assert(!high->read(high->cookie, 65536 - 2, 4)); /* crosses two mappings */

    begin(0x101, 0);
    w32(request + 24, first_id + count * stride);
    w32(request + 28, 1);
    w32(request + 32, 1);
    w32(request + 36, 1);
    send(g, 0, 40, 4096);
    assert(r32(reply()) == 0x1201);
    w32(request + 24, first_id);
    send(g, 0, 40, 4096);
    assert(r32(reply()) == 0x1205);

    begin(0x102, 0);
    for (unsigned i = 0; i < 3; i++) {
        w32(request + 24, blobs[i]);
        ok(g, 32);
        assert(!high->read(high->cookie, offsets[i] + 4, 4));
    }
    for (unsigned i = 0; i < count; i++) {
        w32(request + 24, first_id + i * stride);
        ok(g, 32);
    }
    if (getenv("HV_BENCH_GPU"))
        printf("%u GPU resources created: %.3f ms, %u alternating BAR reads: %.3f ms\n",
               count, 1000.0 * creation / CLOCKS_PER_SEC, reads, 1000.0 * elapsed / CLOCKS_PER_SEC);
}

static void *finish_thread(void *p) {
    Fake *f = p;
    f->done(f->cookie, f->ctx, f->ring, f->token);
    return NULL;
}

static void test_fence_burst(HvVirtioGpu *g) {
    const unsigned count = 512;
    uint64_t tokens[512];
    HvVirtioGpuStats stats;
    fake.delayed = 1;
    begin(0x104, 0);
    w32(request + 32, 64);
    w32(request + 36, 64);
    w32(request + 40, 8);
    const unsigned rounds = getenv("HV_BENCH_GPU") ? 100 : 1;
    clock_t callback_time = 0, retire_time = 0;
    for (unsigned round = 0; round < rounds; round++) {
        for (unsigned i = 0; i < count; i++) {
            ok(g, 48);
            tokens[i] = fake.token;
        }
        hv_virtio_gpu_get_stats(g, &stats);
        assert(stats.pending_fences == count);
        clock_t start = clock();
        /* Out-of-order, duplicate, wrong-ring and stale notifications. */
        fake.done(fake.cookie, fake.ctx, fake.ring + 1, tokens[count - 1]);
        for (unsigned i = count; i > 0; i--)
            fake.done(fake.cookie, fake.ctx, fake.ring, tokens[i - 1]);
        fake.done(fake.cookie, fake.ctx, fake.ring, tokens[0]);
        callback_time += clock() - start;
        start = clock();
        poll_device(g);
        retire_time += clock() - start;
        hv_virtio_gpu_get_stats(g, &stats);
        assert(!stats.pending_fences && stats.scanout_ready);
        fake.done(fake.cookie, fake.ctx, fake.ring, tokens[count - 1]);
        assert(!hv_virtio_gpu_has_work(g));
    }
    /* Retire alternating entries, then append behind the remaining tail. */
    for (unsigned i = 0; i < count; i++) {
        ok(g, 48);
        tokens[i] = fake.token;
    }
    for (unsigned i = 1; i < count; i += 2)
        fake.done(fake.cookie, fake.ctx, fake.ring, tokens[i]);
    poll_device(g);
    hv_virtio_gpu_get_stats(g, &stats);
    assert(stats.pending_fences == count / 2);
    for (unsigned i = 1; i < count; i += 2) {
        ok(g, 48);
        tokens[i] = fake.token;
    }
    for (unsigned i = count; i > 0; i--)
        fake.done(fake.cookie, fake.ctx, fake.ring, tokens[i - 1]);
    poll_device(g);
    hv_virtio_gpu_get_stats(g, &stats);
    assert(!stats.pending_fences && stats.scanout_ready);
    fake.delayed = 0;
    if (getenv("HV_BENCH_GPU"))
        printf("%u rounds of %u GPU fence callbacks: %.3f ms, retirement: %.3f ms\n",
               rounds, count, 1000.0 * callback_time / CLOCKS_PER_SEC,
               1000.0 * retire_time / CLOCKS_PER_SEC);
}
int main(void) {
    hv_self = machine.cpu = &cpus[0];
    machine.nram = 1;
    machine.ram[0] = (HvRam){.pa = WINVIRT_RAM_PA, .size = sizeof ram, .host = ram};
    HvPcie *bus = hv_pcie_create(&machine, NULL, WINVIRT_PCIE_ECAM_PA, WINVIRT_PCIE_ECAM_SZ,
                                 WINVIRT_PCIE_MMIO_PA, WINVIRT_PCIE_MMIO_SZ, WINVIRT_INTID_PCIE);
    assert(bus);
    hv_pcie_add_high_mmio(bus, WINVIRT_PCIE_HIGH_PA, WINVIRT_PCIE_HIGH_SZ);
    WinGpuBackend b = backend();
    HvVirtioGpu *g = hv_virtio_gpu_create(&machine, bus, &b);
    assert(g && !b.opaque);
    v = bus->dev[1]->opaque;
    assert(v->pci.config[0] == 0xf4 && v->pci.config[2] == 0x50 && v->pci.config[3] == 0x10);
    assert((v->features & 31) == 27 && v->pci.config[0x71] == 0x84 && v->pci.config[0x87] == 8 &&
           v->pci.config[0x89] == 1);
    Window *ecam = &windows[0];
    uint64_t cfg = UINT64_C(1) << 15;
    ecam->write(ecam->cookie, cfg + 0x10, 0, 4);
    ecam->write(ecam->cookie, cfg + 0x14, WINVIRT_PCIE_HIGH_PA >> 32, 4);
    ecam->write(ecam->cookie, cfg + 4, 6, 2);
    assert(hv_pci_bar_addr(&v->pci, 0) == WINVIRT_PCIE_HIGH_PA);
    assert(windows[2].base == WINVIRT_PCIE_HIGH_PA);
    for (unsigned q = 0; q < 2; q++)
        v->q[q] = (HvVirtq){.size = 16,
                            .enabled = 1,
                            .desc = WINVIRT_RAM_PA + 0x1000 + q * 0x400,
                            .avail = WINVIRT_RAM_PA + 0x2000 + q * 0x400,
                            .used = WINVIRT_RAM_PA + 0x3000 + q * 0x400};
    v->status = 4;
    for (unsigned i = 0; i < 1000; i++)
        poll_device(g);
    assert(fake.polls == 0);
    begin(0x100, 0);
    queue_request(0, 24, 4096);
    assert(hv_virtio_gpu_has_work(g));
    poll_device(g);
    assert(fake.polls == 1 && !hv_virtio_gpu_has_work(g) && !atomic_load(&wake_notifications));
    assert(r32(reply()) == 0x1101 && r32(reply() + 32) == 1280 && r32(reply() + 36) == 720);
    assert(irq_level && v->pci.bar_read(&v->pci, 4, 0x1000, 1) == 1 && !irq_level);
    hv_self = &cpus[1];
    queue_request(0, sizeof request, 4096);
    kick(0);
    assert(atomic_load(&wake_notifications) == 1);
    hv_self = machine.cpu;
    poll_device(g);
    assert(r32(reply()) == 0x1101 && r32(reply() + 32) == 1280 && r32(reply() + 36) == 720);
    begin(0x108, 0);
    send(g, 0, 32, 4096);
    assert(r32(reply()) == 0x1102 && r32(reply() + 24) == 7 && r32(reply() + 32) == 60);
    begin(0x109, 0);
    w32(request + 24, 7);
    send(g, 0, 32, 4096);
    assert(r32(reply()) == 0x1103 && r32(reply() + 24) == 1);
    begin(0x10a, 0);
    send(g, 0, 32, 4096);
    assert(r32(reply()) == 0x1104 && r32(reply() + 24) == 128);
    unsigned sum = 0;
    for (unsigned i = 0; i < 128; i++)
        sum += reply()[32 + i];
    assert(!(sum & 255));
    begin(0x108, 0);
    w32(request + 24, 1);
    send(g, 0, 32, 4096);
    assert(r32(reply()) == 0x1102 && r32(reply() + 24) == 2);
    begin(0x108, 0);
    w32(request + 24, 2);
    send(g, 0, 32, 4096);
    assert(r32(reply()) == 0x1205);
    begin(0x100, 0);
    send(g, 0, 24, 24);
    assert(r32(reply()) == 0x1205);
    begin(0x200, 3);
    w32(request + 24, 4);
    w32(request + 28, 7);
    memcpy(request + 32, "test", 4);
    ok(g, 96);
    test_resource_index(g, &windows[2]);
    make_blob(g, 8);
    make_blob(g, 9);
    begin(0x208, 0);
    w32(request + 24, 8);
    send(g, 0, 40, 4096);
    assert(r32(reply()) == 0x1106 && r32(reply() + 24) == 1);
    Window *high = &windows[2];
    high->write(high->cookie, 36, 0x7cab391e, 4);
    assert(r32(fake.blob[8] + 36) == 0x7cab391e);
    assert(high->read(high->cookie, 36, 4) == 0x7cab391e);
    begin(0x208, 0);
    w32(request + 24, 9);
    send(g, 0, 40, 4096);
    assert(r32(reply()) == 0x1205);
    w64(request + 32, 1);
    send(g, 0, 40, 4096);
    assert(r32(reply()) == 0x1205);
    w64(request + 32, 65536);
    send(g, 0, 40, 4096);
    assert(r32(reply()) == 0x1106);
    begin(0x207, 3);
    w32(request + 4, 3);
    w64(request + 8, UINT64_C(0x123456789));
    request[20] = 2;
    w32(request + 24, 8);
    w32(request + 32, 0x12345678);
    fake.delayed = 1;
    uint16_t before = used(0);
    send(g, 0, 40, 4096);
    assert(used(0) == before && fake.submitted == 1);
    unsigned wakes_before_fence = atomic_load(&wake_notifications);
    assert(hv_virtio_gpu_has_work(g));
    fake.done(fake.cookie, fake.ctx, 3, fake.token);
    poll_device(g);
    assert(used(0) == before && atomic_load(&wake_notifications) == wakes_before_fence);
    pthread_t t;
    assert(!pthread_create(&t, NULL, finish_thread, &fake));
    pthread_join(t, NULL);
    assert(atomic_load(&wake_notifications) == wakes_before_fence + 1);
    poll_device(g);
    assert(used(0) == before + 1 && r32(reply()) == 0x1100 && r32(reply() + 4) == 3 &&
           r32(reply() + 8) == 0x23456789 && reply()[20] == 2);
    assert(!hv_virtio_gpu_has_work(g));
    fake.delayed = 0;
    begin(0x10d, 0);
    w32(request + 32, 64);
    w32(request + 36, 64);
    w32(request + 44, 8);
    w32(request + 48, 64);
    w32(request + 52, 64);
    w32(request + 56, 1);
    w32(request + 64, 256);
    ok(g, 96);
    WinRamfb frame;
    assert(hv_virtio_gpu_frame_info(g, &frame) == 1 && frame.width == 64 &&
           hv_virtio_gpu_metal_texture(g, &frame) == &fake);
    uint64_t frame_revision, cursor_revision, first_frame;
    hv_virtio_gpu_revisions(g, &first_frame, &cursor_revision);
    assert(first_frame > 0);
    begin(0x104, 0);
    w32(request + 32, 64);
    w32(request + 36, 64);
    w32(request + 40, 9);
    ok(g, 48);
    hv_virtio_gpu_revisions(g, &frame_revision, &cursor_revision);
    assert(frame_revision == first_frame && hv_virtio_gpu_frame_info(g, &frame) == 1);

    fake.delayed = 1;
    before = used(0);
    w32(request + 40, 8);
    send(g, 0, 48, 4096);
    hv_virtio_gpu_revisions(g, &frame_revision, &cursor_revision);
    /* Windows gets the unfenced command back while the host waits to draw. */
    assert(frame_revision == first_frame && used(0) == before + 1 && r32(reply()) == 0x1100);
    assert(hv_virtio_gpu_frame_info(g, &frame) == -1);
    HvVirtioGpuStats gpu_stats;
    hv_virtio_gpu_get_stats(g, &gpu_stats);
    assert(gpu_stats.control_requests > 0 && gpu_stats.device_status == 4 &&
           gpu_stats.last_command == 0x104 && gpu_stats.pending_fences == 1);
    fake.done(fake.cookie, fake.ctx, fake.ring, fake.token);
    poll_device(g);
    hv_virtio_gpu_revisions(g, &frame_revision, &cursor_revision);
    assert(frame_revision == first_frame + 1 && used(0) == before + 1);
    assert(hv_virtio_gpu_frame_info(g, &frame) == 1);
    fake.delayed = 0;
    test_fence_burst(g);
    uint8_t pixels[64 * 64 * 4];
    assert(hv_virtio_gpu_frame_blit(g, &frame, pixels, sizeof pixels, 256));
    assert(r32(pixels + 36) == 0x7cab391e);
    uint8_t aligned_pixels[64 * 512];
    memset(aligned_pixels, 0xa5, sizeof aligned_pixels);
    assert(hv_virtio_gpu_frame_blit(g, &frame, aligned_pixels, sizeof aligned_pixels, 512));
    for (unsigned y = 0; y < 64; y++) {
        assert(!memcmp(aligned_pixels + y * 512, pixels + y * 256, 256));
        for (unsigned x = 256; x < 512; x++)
            assert(aligned_pixels[y * 512 + x] == 0xa5);
    }
    WinRamfb changed = frame;
    changed.width++;
    assert(!hv_virtio_gpu_frame_blit(g, &changed, pixels, sizeof pixels, 256));

    /* A desktop mode change can use only part of a padded backing surface. */
    begin(0x10d, 0);
    w32(request + 24, 3);
    w32(request + 28, 2);
    w32(request + 32, 32);
    w32(request + 36, 32);
    w32(request + 44, 8);
    w32(request + 48, 64);
    w32(request + 52, 64);
    w32(request + 56, 1);
    w32(request + 64, 256);
    memset(fake.blob[8] + 2 * 256 + 3 * 4, 0x7e, 32 * 4);
    ok(g, 96);
    WinRamfb crop;
    assert(hv_virtio_gpu_frame_info(g, &crop) == 1 && crop.width == 32 && crop.height == 32 &&
           hv_virtio_gpu_frame_blit(g, &crop, pixels, sizeof pixels, 128) && pixels[0] == 0x7e);
    unsigned texture_requests = fake.texture_requests;
    ok(g, 96);
    assert(hv_virtio_gpu_frame_info(g, &crop) == 1 && fake.texture_requests == texture_requests);
    w32(request + 24, 33);
    send(g, 0, 96, 4096);
    assert(r32(reply()) == 0x1205 && hv_virtio_gpu_frame_info(g, &crop) == 1 && crop.width == 32);
    hv_virtio_gpu_get_stats(g, &gpu_stats);
    assert(gpu_stats.last_failed_command == 0x10d && gpu_stats.last_error == 0x1205 &&
           gpu_stats.scanout == 8 && gpu_stats.scanout_ready);
    begin(0x102, 0);
    w32(request + 24, 8);
    ok(g, 32);
    assert(!hv_virtio_gpu_frame_info(g, &frame) && fake.released == 1);
    /* A CPU framebuffer and cursor still work before a guest 3D context runs. */
    begin(0x101, 0);
    w32(request + 24, 2);
    w32(request + 28, 1);
    w32(request + 32, 64);
    w32(request + 36, 64);
    ok(g, 40);
    begin(0x106, 0);
    w32(request + 24, 2);
    w32(request + 28, 4);
    for (unsigned i = 0; i < 4; i++) {
        unsigned addr = 0x40000 + i * 0x4000;
        memset(ram + addr, 0x96, 4096);
        w64(request + 32 + 16 * i, WINVIRT_RAM_PA + addr);
        w32(request + 40 + 16 * i, 4096);
    }
    ok(g, 96);
    begin(0x105, 0);
    w32(request + 32, 64);
    w32(request + 36, 64);
    w32(request + 48, 2);
    ok(g, 56);
    begin(0x103, 0);
    w32(request + 32, 64);
    w32(request + 36, 64);
    w32(request + 44, 2);
    ok(g, 48);
    assert(hv_virtio_gpu_frame_info(g, &frame) == 1 &&
           hv_virtio_gpu_frame_blit(g, &frame, pixels, sizeof pixels, 256) && pixels[0] == 0x96);
    for (unsigned i = 0; i < sizeof pixels; i++) assert(pixels[i] == 0x96);

    uint64_t uploaded;
    hv_virtio_gpu_revisions(g, &uploaded, &cursor_revision);
    /* At x=62 both rows are partially copied and the source skips to the
       next noncontiguous backing span between them. */
    memset(ram + 0x40ff8, 0x74, 8);
    memset(ram + 0x440f8, 0x25, 8);
    begin(0x105, 0);
    w32(request + 24, 62);
    w32(request + 28, 15);
    w32(request + 32, 2);
    w32(request + 36, 2);
    w64(request + 40, 4088);
    w32(request + 48, 2);
    ok(g, 56);
    memset(aligned_pixels, 0xa5, sizeof aligned_pixels);
    assert(hv_virtio_gpu_frame_update(g, &frame, frame.addr, uploaded, aligned_pixels,
                                      sizeof aligned_pixels, 512));
    assert(aligned_pixels[15 * 512 + 248] == 0x74 && aligned_pixels[16 * 512 + 248] == 0x25);
    assert(aligned_pixels[15 * 512 + 247] == 0xa5 && aligned_pixels[15 * 512 + 256] == 0xa5);
    assert(aligned_pixels[17 * 512 + 248] == 0xa5);
    hv_virtio_gpu_revisions(g, &frame_revision, &cursor_revision);
    assert(frame_revision == uploaded + 1);
    w64(request + 40, sizeof pixels - 8);
    send(g, 0, 56, 4096);
    assert(r32(reply()) == 0x1205);
    assert(hv_virtio_gpu_frame_blit(g, &frame, pixels, sizeof pixels, 256) && pixels[4088] == 0x74);

    /* Multiple unseen updates are combined; an upload that is too far behind
       falls back to the full frame, including unchanged pixels. */
    begin(0x105, 0);
    w32(request + 32, 1);
    w32(request + 36, 1);
    w32(request + 48, 2);
    ram[0x40000] = 0x39;
    ok(g, 56);
    memset(aligned_pixels, 0xa5, sizeof aligned_pixels);
    assert(hv_virtio_gpu_frame_update(g, &frame, frame.addr, uploaded, aligned_pixels,
                                      sizeof aligned_pixels, 512));
    assert(aligned_pixels[0] == 0x39 && aligned_pixels[16 * 512 + 248] == 0x25);
    assert(aligned_pixels[17 * 512] == 0xa5);
    for (unsigned i = 0; i < 16; i++) ok(g, 56);
    assert(hv_virtio_gpu_frame_update(g, &frame, frame.addr, uploaded, aligned_pixels,
                                      sizeof aligned_pixels, 512));
    assert(aligned_pixels[17 * 512] == 0x96);
    begin(0x300, 0);
    w32(request + 28, 45);
    w32(request + 32, 66);
    w32(request + 40, 2);
    w32(request + 44, 3);
    w32(request + 48, 4);
    send(g, 1, 56, 0);
    int32_t position[4];
    assert(hv_virtio_gpu_cursor(g, pixels, sizeof pixels, position) && position[0] == 45 &&
           position[1] == 66 && position[2] == 3 && position[3] == 4);
    uint64_t base_frame, base_cursor;
    hv_virtio_gpu_revisions(g, &base_frame, &base_cursor);
    uint64_t cursor_image = hv_virtio_gpu_cursor_image_revision(g);
    begin(0x301, 0);
    w32(request + 28, 100);
    w32(request + 32, 200);
    send(g, 1, 56, 0);
    assert(hv_virtio_gpu_cursor(g, pixels, sizeof pixels, position) && position[0] == 100);
    assert(hv_virtio_gpu_cursor(g, NULL, 0, position) && position[1] == 200);
    assert(hv_virtio_gpu_cursor_image_revision(g) == cursor_image);
    hv_virtio_gpu_revisions(g, &frame_revision, &cursor_revision);
    assert(frame_revision == base_frame && cursor_revision == base_cursor + 1);
    send(g, 1, 56, 0);
    hv_virtio_gpu_revisions(g, &frame_revision, &cursor_revision);
    assert(frame_revision == base_frame && cursor_revision == base_cursor + 1);

    /* A crop translates resource-space damage into scanout coordinates. */
    begin(0x103, 0);
    w32(request + 24, 8);
    w32(request + 28, 8);
    w32(request + 32, 32);
    w32(request + 36, 32);
    w32(request + 44, 2);
    ok(g, 48);
    assert(hv_virtio_gpu_frame_info(g, &frame) == 1 && frame.width == 32 && frame.height == 32);
    hv_virtio_gpu_revisions(g, &uploaded, &cursor_revision);
    begin(0x105, 0);
    w32(request + 24, 6);
    w32(request + 28, 7);
    w32(request + 32, 4);
    w32(request + 36, 2);
    w64(request + 40, 7 * 256 + 6 * 4);
    w32(request + 48, 2);
    memset(ram + 0x40000 + 8 * 256 + 6 * 4, 0x51, 16);
    ok(g, 56);
    memset(aligned_pixels, 0xa5, sizeof aligned_pixels);
    assert(hv_virtio_gpu_frame_update(g, &frame, frame.addr, uploaded, aligned_pixels,
                                      sizeof aligned_pixels, 512));
    assert(aligned_pixels[0] == 0x51 && aligned_pixels[7] == 0x51 && aligned_pixels[8] == 0xa5);
    assert(aligned_pixels[512] == 0xa5);

    /* Windows' GDI path uses a typed 3D resource and a VirGL shadow context. */
    begin(0x200, 4);
    w32(request + 24, 4);
    w32(request + 28, 2);
    memcpy(request + 32, "test", 4);
    ok(g, 96);
    begin(0x204, 0);
    w32(request + 24, 10);
    w32(request + 28, 2);
    w32(request + 32, 1);
    w32(request + 36, 1u << 18);
    w32(request + 40, 64);
    w32(request + 44, 64);
    w32(request + 48, 1);
    w32(request + 52, 1);
    ok(g, 72);
    begin(0x202, 4);
    w32(request + 24, 10);
    ok(g, 32);
    begin(0x103, 0);
    w32(request + 32, 64);
    w32(request + 36, 64);
    w32(request + 44, 10);
    ok(g, 48);
    /* A native texture can be presented even when a CPU snapshot is unavailable. */
    assert(hv_virtio_gpu_frame_info(g, &frame) == 1 &&
           hv_virtio_gpu_metal_texture(g, &frame) == &fake &&
           !hv_virtio_gpu_frame_blit(g, &frame, pixels, sizeof pixels, 256) && !fake.readbacks);
    fake.force_readback = 1;
    ok(g, 48);
    assert(hv_virtio_gpu_frame_info(g, &frame) == 1 &&
           hv_virtio_gpu_frame_blit(g, &frame, pixels, sizeof pixels, 256) && pixels[0] == 0x88);
    memset(fake.blob[10], 0x91, sizeof pixels);
    begin(0x104, 0);
    w32(request + 32, 64);
    w32(request + 36, 64);
    w32(request + 40, 10);
    ok(g, 48);
    assert(fake.readbacks == 2 && hv_virtio_gpu_frame_blit(g, &frame, pixels, sizeof pixels, 256) &&
           pixels[0] == 0x91);
    /* Multiple desktop refreshes in one GPU poll share a single readback. */
    before = used(0);
    queue_request(0, 48, 4096);
    queue_request(0, 48, 4096);
    kick(0);
    poll_device(g);
    assert(used(0) == before + 2 && fake.readbacks == 3);
    begin(0x209, 0);
    w32(request + 24, 9);
    ok(g, 32);
    begin(0x208, 0);
    w32(request + 24, 9);
    w64(request + 32, HV_GPU_HOSTMEM_SIZE - 65536);
    send(g, 0, 40, 4096);
    assert(r32(reply()) == 0x1106);
    high->write(high->cookie, HV_GPU_HOSTMEM_SIZE - 8, UINT64_C(0x189abcdef1234567), 8);
    assert(high->read(high->cookie, HV_GPU_HOSTMEM_SIZE - 8, 8) == UINT64_C(0x189abcdef1234567));
    assert(high->read(high->cookie, HV_GPU_HOSTMEM_SIZE - 4, 8) == 0);
    begin(0x207, 99);
    w32(request + 24, 8);
    send(g, 0, 40, 4096);
    assert(r32(reply()) == 0x1204);
    begin(0x101, 0);
    w32(request + 24, 22);
    w32(request + 28, 1);
    w32(request + 32, UINT32_MAX);
    w32(request + 36, 2);
    send(g, 0, 40, 4096);
    assert(r32(reply()) == 0x1205);
    begin(0x207, 3);
    w32(request + 4, 1);
    w32(request + 24, 8);
    w32(request + 32, 0x12345678);
    fake.delayed = 1;
    send(g, 0, 40, 4096);
    v->pci.bar_write(&v->pci, 4, 0x14, 0, 1);
    assert(hv_virtio_gpu_has_work(g));
    poll_device(g);
    assert(v->status == 0 && fake.resets == 1);
    fake.done(fake.cookie, fake.ctx, fake.ring, fake.token);
    assert(!hv_virtio_gpu_has_work(g));
    poll_device(g);
    assert(!hv_virtio_gpu_frame_info(g, &frame));
    hv_virtio_gpu_destroy(g);
    assert(fake.destroyed == 1 && fake.unrefs == 6 && dma_writes > 0);
    free(bus);
    puts("PASS: VirtIO/PCI transport, idle polling, wakeups, Neptune capset, blob aperture/bounds, "
         "asynchronous fences, padded scanout, cursor, reset and teardown");
}
