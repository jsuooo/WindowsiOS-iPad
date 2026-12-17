/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Exercise the actual branch-cache code on non-ARM build hosts too. */
#include "machine.h"
#include "mmu.h"
#include "exception.h"
#include "guest_cpu.h"

#undef NDEBUG
#include <assert.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static HvMachine machine;
static HvCpu cpu;
static uint32_t code;

/* No guest code, I/O or exceptions are needed for these tests. */
void hv_cpu_kick(HvCpu *c) { c->exit_req = 1; }
void hv_ret_clear(HvCpu *c) { c->ret_salt[0] = c->ret_salt[1] = 1ull << 48; }
void *hv_phys_ptr(HvMachine *m, uint64_t pa, uint64_t len) {
    (void)m; (void)pa; (void)len; abort();
}
HvRam *hv_ram_lookup(HvMachine *m, uint64_t pa) {
    (void)m; (void)pa; abort();
}
void hv_raise_sync(HvCpu *c, uint32_t ec, uint32_t iss, uint64_t far, uint64_t pc) {
    (void)c; (void)ec; (void)iss; (void)far; (void)pc; abort();
}
void hv_raise_abort(HvCpu *c, int insn, uint64_t va, uint32_t fsc, int wnr, int s1ptw, uint64_t pc) {
    (void)c; (void)insn; (void)va; (void)fsc; (void)wnr; (void)s1ptw; (void)pc; abort();
}

static void fill(uint64_t va) {
    HvBlock block = {.va = va, .code = &code};
    hv_ijc_fill(&cpu, &block);
}

static int cached(uint64_t va) {
    uint64_t tag = va ^ cpu.ijc_salt[0];
    uint64_t *entry = cpu.pc_state->ijc + (size_t)hv_ijc_index(tag) * 2;
    return entry[0] == tag || entry[2] == tag;
}

static void select_asid(uint16_t id) {
    cpu.ttbr1_el1 = (uint64_t)id << 48;
    hv_ijc_switch(&cpu);
}

static void test_invalidation(void) {
    const uint64_t page = 0x1234000, other = page + 4096;
    HvPerCpu *p = cpu.pc_state;
    select_asid(1);
    fill(page);
    fill(page + 4092);
    fill(other);
    assert(p->ucode_count == 2);
    select_asid(2);
    fill(page);
    hv_ijc_drop_va(&cpu, page, 1);
    assert(cached(page));
    select_asid(1);
    assert(!cached(page) && !cached(page + 4092) && cached(other));
    hv_ijc_drop_range(&cpu, other, 4096, 1);
    assert(!cached(other));

    for (int i = 0; i < 8; i++) {
        hv_ijc_reset(&cpu, 0);
        assert(!p->ucode_count && !cached(page));
        fill(page);
        assert(p->ucode_count == 1);
        assert(hv_tlbi_drop_remote_va(&cpu, page, 1) == 1 && !cached(page));
    }

    /* Reissue id 1 after wrap. Neither its old branch nor its set entry
       can be reused, even when the page and ASID match exactly. */
    cpu.next_cid = 0xffff;
    select_asid(3);
    assert(cpu.ijc_salt[0] == 0xffffull << 48);
    fill(other);
    select_asid(4);
    assert(cpu.ijc_salt[0] == 1ull << 48);
    assert(!cached(page) && !cached(other) && !p->ucode_count);
    fill(page);
    assert(p->ucode_count == 1);
    hv_ijc_drop_va(&cpu, page, 4);
    assert(!cached(page));
}

static void test_page_set(void) {
    /* Enough keys to collide and force linear probing. Repeat after retirement. */
    for (unsigned round = 0; round < 3; round++) {
        hv_ijc_reset(&cpu, 0);
        for (int pass = 0; pass < 2; pass++)
            for (uint64_t i = 0; i < 32768; i++)
                hv_ucode_add(&cpu, (i * 7919) << HV_TLB_PAGE_BITS);
        assert(cpu.pc_state->ucode_count == 32768);
    }
    hv_ijc_reset(&cpu, 0);
    uint64_t salt = cpu.ijc_salt[0];
    for (uint64_t i = 0; i <= (1u << (HV_UCODE_BITS - 1)); i++)
        hv_ucode_add(&cpu, i << HV_TLB_PAGE_BITS);
    assert(cpu.ijc_salt[0] != salt && cpu.pc_state->ucode_count == 1);

    /* Force the keyed filter to reset on a fill. Re-filling this same
       page must still let a subsequent invalidation find it. */
    const uint64_t page = 0x800000;
    HvPerCpu *p = cpu.pc_state;
    memset(p->ijc_keyed, 0, sizeof p->ijc_keyed);
    p->ijc_keyed_count = 1u << 17;
    fill(page);
    assert(!cached(page));
    fill(page);
    assert(cached(page));
    hv_ijc_drop_va(&cpu, page, 4);
    assert(!cached(page));
}

static void test_cpu_counts(void) {
    assert(win_cpu_count(0, 10) == 4);
    assert(win_cpu_count(-1, 6) == 4);
    assert(win_cpu_count(99, 10) == 4);
    assert(win_cpu_count(4, 2) == 2);
    assert(win_cpu_count(6, 6) == 5);
    assert(win_cpu_count(6, 8) == 6);
    assert(win_cpu_count(8, 10) == 8);
    assert(win_cpu_limit(16) == HV_MAX_CPUS);
}

static void test_write_hints(void) {
    static uint8_t memory[4096];
    uint8_t is_code = 0;
    uint64_t hints[HV_MAX_CPUS] = {0};
    HvRam *ram = &machine.ram[0];
    *ram = (HvRam){.pa = 4096, .size = sizeof memory, .host = memory, .code_pages = &is_code};
    machine.nram = 1;
    for (unsigned i = 0; i < HV_MAX_CPUS; i++) {
        ram->whint[i] = &hints[i];
        cpu.index = i;
        uint64_t pa;
        assert(!hv_mmu_access(&cpu, ram->pa, HV_ACC_WRITE, 0, &pa) && pa == ram->pa);
        assert(hints[i] && hv_tlb_ent(&cpu, 1, 0)->write_tag != HV_TLB_INVALID);
        if (i) assert(!hints[i - 1]);
        hv_tlb_protect_code_page(&cpu, ram, 0);
        assert(!hints[i] && hv_tlb_ent(&cpu, 1, 0)->write_tag == HV_TLB_INVALID);
    }
    cpu.index = 0;
    for (int i = 0; i < HV_USER_FILLS * 2; i++) {
        uint64_t pa;
        assert(!hv_mmu_access(&cpu, ram->pa, HV_ACC_READ, 0, &pa));
    }
    assert(cpu.nuser_fills == 1);
    hv_tlb_flush_user(&cpu);
    assert(!cpu.nuser_fills && hv_tlb_ent(&cpu, 1, 0)->read_tag == HV_TLB_INVALID);
    uint64_t pa;
    assert(!hv_mmu_access(&cpu, ram->pa, HV_ACC_READ, 0, &pa) && cpu.nuser_fills == 1);
    hv_tlb_flush(&cpu);
    machine.nram = 0;
    *ram = (HvRam){0};
}

static void test_large_tlb_flush(void) {
    static uint8_t memory[32u << 20];
    static uint8_t code_pages[sizeof memory / 4096];
    HvRam *ram = &machine.ram[0];
    *ram = (HvRam){.pa = 4096, .size = sizeof memory, .host = memory, .code_pages = code_pages, .readonly = 1};
    machine.nram = 1;
    const unsigned pages = HV_KERNEL_FILLS + 512;
    for (unsigned layout = 0; layout < 2; layout++) {
        hv_tlb_tmajor = (int)layout;
        hv_tlb_flush(&cpu);
        for (unsigned i = 0; i < pages; i++) {
            uint64_t pa;
            assert(!hv_mmu_access(&cpu, ram->pa + (uint64_t)i * 4096, HV_ACC_READ, 0, &pa));
        }
        assert(cpu.nuser_fills > HV_USER_FILLS);
        /* A range may begin inside a cached page, even after the fill list overflows. */
        hv_tlb_flush_user_range(&cpu, UINT64_C(0xab00000000001001), 4096);
        assert(hv_tlb_ent(&cpu, 1, 0)->read_tag == HV_TLB_INVALID);
        assert(hv_tlb_ent(&cpu, 2, 0)->read_tag == HV_TLB_INVALID);
        assert(hv_tlb_ent(&cpu, 3, 0)->read_tag != HV_TLB_INVALID);
        /* This slot was refilled with a kernel mapping after the user fill. */
        HvTlbEntry *kernel = hv_tlb_ent(&cpu, 1, 0);
        kernel->read_tag = UINT64_C(0xffff800000001000) - HV_TLB_ADJ;
        hv_tlb_flush_user(&cpu);
        for (unsigned i = 1; i < pages; i++)
            assert(hv_tlb_ent(&cpu, i + 1, 0)->read_tag == HV_TLB_INVALID);
        assert(kernel->read_tag != HV_TLB_INVALID && !cpu.nuser_fills);

        for (unsigned i = 0; i < pages; i++) {
            uint64_t pa;
            assert(!hv_mmu_access(&cpu, ram->pa + (uint64_t)i * 4096, HV_ACC_READ, 0, &pa));
        }
        hv_tlb_switch_user(&cpu, 1ull << 48, 2ull << 48);
        for (unsigned i = 0; i < pages; i++)
            assert(hv_tlb_ent(&cpu, i + 1, 0)->read_tag == HV_TLB_INVALID);

        /* Read-only 1 GiB block at the kernel's high VA, with 4 KiB pages. */
        uint64_t saved_tcr = cpu.tcr_el1, saved_ttbr1 = cpu.ttbr1_el1;
        const uint64_t kernel_base = UINT64_C(0xffff800000000000);
        uint64_t next_table = 8192 | 3, block = 1 | (1u << 10) | (2u << 6);
        memcpy(memory + 256 * 8, &next_table, 8);
        memcpy(memory + 4096, &block, 8);
        cpu.ttbr1_el1 = ram->pa;
        cpu.tcr_el1 = 16ull << 16;
        cpu.sctlr_el1 = 1;
        if (getenv("HV_BENCH_CPU")) {
            const unsigned rounds = 3000;
            uint64_t pa;
            for (unsigned i = 0; i < 128; i++)
                assert(!hv_mmu_access(&cpu, kernel_base + (uint64_t)i * 4096, HV_ACC_READ, 1, &pa));
            clock_t start = clock();
            for (unsigned i = 0; i < rounds; i++)
                hv_tlb_flush_kernel_range(&cpu, kernel_base + (24u << 20), 32u << 20);
            printf("%u 32 MiB kernel TLB invalidations with 128 unrelated entries, layout %u: %.3f ms\n",
                   rounds, layout, 1000.0 * (clock() - start) / CLOCKS_PER_SEC);
        }
        for (unsigned i = 0; i < pages; i++) {
            uint64_t pa;
            assert(!hv_mmu_access(&cpu, kernel_base + 4096 + (uint64_t)i * 4096,
                                  HV_ACC_READ, 1, &pa));
        }
        assert(cpu.nkernel_fills > HV_KERNEL_FILLS);
        HvTlbEntry *first = hv_tlb_ent(&cpu, 2, 1);
        HvTlbEntry *last = hv_tlb_ent(&cpu, pages, 1);
        hv_tlb_flush_kernel_range(&cpu, kernel_base + (pages - 128ull) * 4096, 32u << 20);
        assert(first->read_tag != HV_TLB_INVALID && last->read_tag == HV_TLB_INVALID);
        HvTlbEntry *user = hv_tlb_ent(&cpu, 1, 1);
        user->read_tag = 4096 - HV_TLB_ADJ;
        hv_tlb_flush_kernel(&cpu);
        for (unsigned i = 1; i < pages; i++)
            assert(hv_tlb_ent(&cpu, i + 1, 1)->read_tag == HV_TLB_INVALID);
        assert(user->read_tag != HV_TLB_INVALID && !cpu.nkernel_fills);
        cpu.sctlr_el1 = 0;
        cpu.tcr_el1 = saved_tcr;
        cpu.ttbr1_el1 = saved_ttbr1;
    }
    hv_tlb_flush(&cpu);
    hv_tlb_tmajor = 0;
    machine.nram = 0;
    *ram = (HvRam){0};
}

static void benchmark(void) {
    const int rounds = 2000;
    clock_t start = clock();
    for (int i = 0; i < rounds; i++) {
        for (unsigned j = 0; j < 32; j++) fill(0x100000 + j * 4096);
        hv_ijc_reset(&cpu, 0);
    }
    printf("%d rounds of 32 page fills + user branch-cache reset: %.3f ms\n",
           rounds, 1000.0 * (clock() - start) / CLOCKS_PER_SEC);
    static uint8_t memory[16u << 20];
    static uint8_t code_pages[sizeof memory / 4096];
    machine.nram = 1;
    machine.ram[0] = (HvRam){.pa = 4096, .size = sizeof memory, .host = memory, .code_pages = code_pages, .readonly = 1};
    for (int mode = 0; mode < 2; mode++) {
        clock_t elapsed = 0;
        for (int round = 0; round < 1000; round++) {
            unsigned pages = mode ? 4096 : 32;
            for (unsigned i = 0; i < pages; i++) {
                uint64_t pa;
                assert(!hv_mmu_access(&cpu, 4096ull + (uint64_t)i * 4096, HV_ACC_READ, 0, &pa));
            }
            start = clock();
            hv_tlb_flush_user(&cpu);
            elapsed += clock() - start;
        }
        printf("1000 user TLB flushes, %u pages: %.3f ms\n", mode ? 4096 : 32,
               1000.0 * elapsed / CLOCKS_PER_SEC);
    }
    machine.nram = 0;
    machine.ram[0] = (HvRam){0};
}

int main(void) {
    HvPerCpu *p = &machine.percpu[0];
    cpu.m = &machine;
    cpu.pc_state = p;
    cpu.tcr_el1 = (1ull << 22) | (1ull << 36); /* Windows puts ASID in TTBR1. */
    p->ijc = calloc(HV_IJC_TABLES, HV_IJC_TABLE_BYTES);
    p->ucode = calloc(1u << HV_UCODE_BITS, sizeof *p->ucode);
    p->cid_chunks = calloc(65536, sizeof *p->cid_chunks);
    assert(p->ijc && p->ucode && p->cid_chunks);
    test_cpu_counts();
    test_write_hints();
    test_large_tlb_flush();
    test_invalidation();
    test_page_set();
    if (getenv("HV_BENCH_CPU")) benchmark();
    free(p->ijc);
    free(p->ucode);
    free(p->cid_chunks);
    puts("Windows CPU cache tests passed");
    return 0;
}
