/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "nvme.h"
#include "gicv3.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define RAM_BASE UINT64_C(0x40000000)
static uint8_t memory[64u << 10];
static uint8_t code_pages[sizeof memory / (1 << HV_TLB_PAGE_BITS)];
static uint8_t image[1u << 20];
static unsigned writes;
static const void *last_write_source;
static int read_spans, write_spans, dma_writes;
static uint64_t dma_bytes;

HvRam *hv_ram_lookup(HvMachine *m, uint64_t pa) {
    return pa - m->ram[0].pa < m->ram[0].size ? &m->ram[0] : NULL;
}

int hv_phys_read(HvMachine *m, uint64_t pa, void *buf, unsigned len) {
    HvRam *ram = hv_ram_lookup(m, pa);
    if (!ram || len > ram->size - (pa - ram->pa)) return -1;
    memcpy(buf, ram->host + (pa - ram->pa), len);
    return 0;
}

int hv_phys_write(HvMachine *m, uint64_t pa, const void *buf, unsigned len) {
    HvRam *ram = hv_ram_lookup(m, pa);
    if (!ram || len > ram->size - (pa - ram->pa) || ram->readonly) return -1;
    memcpy(ram->host + (pa - ram->pa), buf, len);
    return 0;
}

int hv_disk_read(HvDisk *disk, uint64_t off, void *buf, uint64_t len) {
    assert(off <= disk->size && len <= disk->size - off);
    memcpy(buf, image + off, len);
    return 0;
}

int hv_disk_readv(HvDisk *disk, uint64_t off, struct iovec *spans, int count) {
    read_spans = count;
    for (int i = 0; i < count; i++) {
        hv_disk_read(disk, off, spans[i].iov_base, spans[i].iov_len);
        off += spans[i].iov_len;
    }
    return 0;
}

void hv_dma_written(HvMachine *m, uint64_t pa, uint64_t len) {
    HvRam *ram = hv_ram_lookup(m, pa);
    assert(ram && len <= ram->size - (pa - ram->pa));
    dma_writes++;
    dma_bytes += len;
}

int hv_disk_write(HvDisk *disk, uint64_t off, const void *buf, uint64_t len) {
    assert(off <= disk->size && len <= disk->size - off);
    writes++;
    last_write_source = buf;
    memcpy(image + off, buf, len);
    return 0;
}

int hv_disk_writev(HvDisk *disk, uint64_t off, struct iovec *spans, int count) {
    write_spans = count;
    for (int i = 0; i < count; i++) {
        hv_disk_write(disk, off, spans[i].iov_base, spans[i].iov_len);
        off += spans[i].iov_len;
    }
    return 0;
}

int hv_disk_flush(HvDisk *disk) { (void)disk; return 0; }

int hv_machine_add_mmio(HvMachine *m, uint64_t pa, uint64_t size, void *opaque,
                        uint64_t (*read)(void *, uint64_t, unsigned),
                        void (*write)(void *, uint64_t, uint64_t, unsigned), const char *name) {
    (void)m; (void)pa; (void)size; (void)opaque; (void)read; (void)write; (void)name;
    return 0;
}

void hv_gicv3_set_irq(HvGic *g, int irq, int level) { (void)g; (void)irq; (void)level; }
void hv_gicv3_pend(HvGic *g, int irq) { (void)g; (void)irq; }
void hv_gicv3_its_msi(HvGicIts *its, uint32_t device, uint32_t event) {
    (void)its; (void)device; (void)event;
}

static unsigned submit(HvNvme *nv, uint8_t opcode, uint64_t lba, uint32_t bytes,
                       uint64_t prp1, uint64_t prp2) {
    uint16_t entry = nv->sq[1].tail;
    uint8_t *command = memory + entry * 64;
    uint32_t nsid = 1, nlb = bytes / 512 - 1;
    command[0] = opcode;
    memcpy(command + 4, &nsid, sizeof nsid);
    memcpy(command + 24, &prp1, sizeof prp1);
    memcpy(command + 32, &prp2, sizeof prp2);
    memcpy(command + 40, &lba, sizeof lba);
    memcpy(command + 48, &nlb, sizeof nlb);
    uint16_t completion = nv->cq[1].tail;
    nv->pci.bar_write(&nv->pci, 0, 0x1008, (entry + 1) % nv->sq[1].size, 4);
    assert(nv->cq[1].tail == (completion + 1) % nv->cq[1].size);
    uint16_t status;
    memcpy(&status, memory + 4096 + completion * 16 + 14, sizeof status);
    return status >> 1;
}

int main(void) {
    static HvMachine machine;
    machine.ram[0] = (HvRam){.pa = RAM_BASE, .size = sizeof memory, .host = memory, .code_pages = code_pages};
    HvPcie bus = {0};
    HvDisk disk = {.size = sizeof image};
    HvNvme *nv = hv_nvme_create(&machine, &bus, &disk, "NVME-TEST");
    assert(nv);
    nv->csts = 1;
    nv->sq[1] = (HvNvmeSq){.pa = RAM_BASE, .size = 16, .cqid = 1, .valid = 1};
    nv->cq[1] = (HvNvmeCq){.pa = RAM_BASE + 4096, .size = 16, .valid = 1};

    memset(memory + 0x4000, 0x51, 4096);
    memset(memory + 0x5000, 0x52, 4096);
    memset(memory + 0x7000, 0x73, 4096);
    assert(submit(nv, 1, 0, 4096, RAM_BASE + 0x4000, 0) == 0);
    assert(last_write_source == memory + 0x4000 && !nv->io_buf);
    assert(memcmp(image, memory + 0x4000, 4096) == 0);

    assert(submit(nv, 1, 0, 8192, RAM_BASE + 0x4000, RAM_BASE + 0x5000) == 0);
    assert(last_write_source == memory + 0x4000 && !nv->io_buf);
    assert(memcmp(image, memory + 0x4000, 8192) == 0);

    assert(submit(nv, 2, 0, 8192, RAM_BASE + 0x8000, RAM_BASE + 0x9000) == 0);
    assert(read_spans == 1 && dma_writes == 1 && dma_bytes == 8192 && !nv->io_buf);
    assert(memcmp(image, memory + 0x8000, 8192) == 0);

    assert(submit(nv, 1, 0, 8192, RAM_BASE + 0x4000, RAM_BASE + 0x7000) == 0);
    assert(write_spans == 2 && !nv->io_buf);
    assert(memcmp(image, memory + 0x4000, 4096) == 0);
    assert(memcmp(image + 4096, memory + 0x7000, 4096) == 0);
    assert(submit(nv, 2, 0, 8192, RAM_BASE + 0x8000, RAM_BASE + 0xa000) == 0);
    assert(read_spans == 2 && dma_writes == 3 && dma_bytes == 16384);
    assert(memcmp(image, memory + 0x8000, 4096) == 0);
    assert(memcmp(image + 4096, memory + 0xa000, 4096) == 0);

    const uint64_t prp_list[] = {RAM_BASE + 0x7000, RAM_BASE + 0xb000};
    memcpy(memory + 0x5000, prp_list, sizeof prp_list);
    memset(memory + 0xb000, 0x8a, 4096);
    assert(submit(nv, 1, 0, 12288, RAM_BASE + 0x4000, RAM_BASE + 0x5000) == 0);
    assert(write_spans == 3 && !nv->io_buf);
    assert(memcmp(image, memory + 0x4000, 4096) == 0);
    assert(memcmp(image + 4096, memory + 0x7000, 4096) == 0);
    assert(memcmp(image + 8192, memory + 0xb000, 4096) == 0);

    /* A list that begins on its final entry chains to a second list.
       The first data span begins partway through a page. */
    const uint64_t next_list = RAM_BASE + 0x3000;
    const uint64_t read_list[] = {RAM_BASE + 0xc000, RAM_BASE + 0xe000, RAM_BASE + 0xf000};
    memcpy(memory + 0x2ff8, &next_list, 8);
    memcpy(memory + 0x3000, read_list, sizeof read_list);
    assert(submit(nv, 2, 0, 12288, RAM_BASE + 0x8800, RAM_BASE + 0x2ff8) == 0);
    assert(read_spans == 3 && dma_bytes == 28672);
    assert(!memcmp(image, memory + 0x8800, 2048));
    assert(!memcmp(image + 2048, memory + 0xc000, 4096));
    assert(!memcmp(image + 6144, memory + 0xe000, 6144));

    machine.watch_pa = RAM_BASE + 0x8010;
    read_spans = 0;
    assert(submit(nv, 2, 0, 512, RAM_BASE + 0x8000, 0) == 0);
    assert(read_spans == 0 && !memcmp(image, memory + 0x8000, 512));
    machine.watch_pa = 0;
    code_pages[8] = 1;
    assert(submit(nv, 2, 0, 512, RAM_BASE + 0x8000, 0) == 0);
    assert(read_spans == 0 && !memcmp(image, memory + 0x8000, 512));
    code_pages[8] = 0;

    unsigned before = writes;
    const unsigned zero_bytes = (128u << 10) + 512;
    memset(image, 0xff, sizeof image);
    assert(submit(nv, 8, 1, zero_bytes, 0, 0) == 0);
    assert(writes - before == 3);
    assert(image[511] == 0xff && image[512 + zero_bytes] == 0xff);
    for (unsigned i = 512; i < 512 + zero_bytes; i++) assert(image[i] == 0);
    assert(submit(nv, 8, sizeof image / 512 - 1, 1024, 0, 0) == 0x80);
    assert(writes - before == 3);
    free(nv->io_buf);
    pthread_mutex_destroy(&nv->mu);
    free(nv);
    puts("PASS: NVMe direct reads, chained PRPs, writes and batched zeroing");
    return 0;
}
