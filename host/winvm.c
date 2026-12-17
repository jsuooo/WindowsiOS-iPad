/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "winvm.h"

#include <CoreFoundation/CoreFoundation.h>
#include <TargetConditionals.h>
#include <os/lock.h>
#include <errno.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ucontext.h>
#include <time.h>
#include <unistd.h>

#include "audio_mac.h"
#include "dispatch.h"
#include "net_slirp.h"
#include "share.h"

static HvMachine m;
static HvCpu cpus[HV_MAX_CPUS];
static pthread_t sec_threads[HV_MAX_CPUS];
static int ncpus = 1;
static HvWinVirt board;
static HvDisk disk0 = {.fd = -1};
static HvDisk disk1 = {.fd = -1};
static int net_on;
static int share_on;
static _Atomic int stop_requested;
static WinRam managed_ram = {.fd = -1};
static _Atomic int storage_ram_active, ram_pressure, ram_io_error, metal_gpu_ready;
static pthread_t ram_writer, kicker;
static os_unfair_lock disk_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock control_lock = OS_UNFAIR_LOCK_INIT;
static int guest_active;

static os_unfair_lock display_lock = OS_UNFAIR_LOCK_INIT;
static CFTypeRef display_layer;
static int display_layer_set;
static _Atomic(HvFbDisplay *) display_fb;
static uint32_t display_width, display_height;

static void (*exit_cb)(int reason);
enum { WINVM_CPU_START_FAILED = -2 };

int hv_winvm_share_up(void) { return share_on; }
HvMachine *hv_winvm_machine(void) { return &m; }
HvWinVirt *hv_winvm_board(void) { return &board; }

const char *hv_winvm_reason_name(int r) {
    switch (r) {
    case WINVM_CPU_START_FAILED: return "could not start a CPU thread. Select fewer vCPUs and retry";
    case -1: return "guest RAM storage writeback failed";
    case HV_EXIT_HALT: return "halt";
    case HV_EXIT_WFI: return "wfi with nothing to wake it";
    case HV_EXIT_UNSUPPORTED: return "unsupported instruction";
    case HV_EXIT_FAULT_LOOP: return "fault loop on exception vector";
    default: return "other";
    }
}

static void board_poll(void) {
    if (net_on) hv_net_poll();
}

static int fail(char *err, size_t n, const char *msg) {
    if (err && n) snprintf(err, n, "%s", msg);
    return -1;
}

static struct sigaction prior_ill, prior_bus, prior_segv;
static void on_ill(int sig, siginfo_t *info, void *ctx) {
    ucontext_t *uc = ctx;
    uint64_t pc = uc->uc_mcontext->__ss.__pc;
    uint64_t rx = (uint64_t)(uintptr_t)m.jit.base;
    uint64_t size = (uint64_t)m.jit.capacity * 4;
    int in_rx = pc >= rx && pc < rx + size;
    if (sig == SIGILL || in_rx) {
        fprintf(stderr, "winvm: signal %d in JIT: host_pc=%llx (rx=%llx +%lld) addr=%p\n",
                sig, (unsigned long long)pc, (unsigned long long)rx, (long long)(pc - rx), info->si_addr);
        for (int i = 0; i < ncpus; i++) {
            fprintf(stderr, "  cpu %d: guest_pc=%llx el=%u sctlr=%llx\n",
                    i, (unsigned long long)cpus[i].pc, cpus[i].el, (unsigned long long)cpus[i].sctlr_el1);
        }
        fflush(stderr);
    }
    struct sigaction *prior = sig == SIGILL ? &prior_ill : sig == SIGBUS ? &prior_bus : &prior_segv;
    sigaction(sig, prior, NULL);
}

static void prepare_cpu_thread(void) {
    static __thread int done;
    if (done) return;
    done = 1;
    stack_t ss = {.ss_sp = malloc(1u << 16), .ss_size = 1u << 16, .ss_flags = 0};
    if (ss.ss_sp) sigaltstack(&ss, NULL);
    sigset_t set;
    sigfillset(&set);
    sigdelset(&set, SIGSEGV);
    sigdelset(&set, SIGBUS);
    sigdelset(&set, SIGILL);
    sigdelset(&set, SIGTRAP);
    sigdelset(&set, SIGFPE);
    pthread_sigmask(SIG_BLOCK, &set, NULL);

    const char *q = getenv("HV_QOS");
#if TARGET_OS_IPHONE
    /* Schedule guest vCPUs on P-cores while staying strictly below UI (USER_INTERACTIVE) */
    qos_class_t c = QOS_CLASS_USER_INITIATED;
#else
    qos_class_t c = QOS_CLASS_USER_INTERACTIVE;
#endif
    if (q && !strcmp(q, "ui")) c = QOS_CLASS_USER_INTERACTIVE;
    else if (q && !strcmp(q, "init")) c = QOS_CLASS_USER_INITIATED;
    else if (q && !strcmp(q, "default")) c = QOS_CLASS_DEFAULT;
    if (c != QOS_CLASS_DEFAULT) pthread_set_qos_class_self_np(c, 0);
}

void hv_winvm_set_display_layer(void *layer) {
    CFTypeRef retained = layer ? CFRetain(layer) : NULL;
    os_unfair_lock_lock(&display_lock);
    CFTypeRef previous = display_layer;
    display_layer = retained;
    display_layer_set = 1;
    HvFbDisplay *fb = atomic_load_explicit(&display_fb, memory_order_acquire);
    if (fb) hv_fb_metal_set_layer(fb, layer);
    os_unfair_lock_unlock(&display_lock);
    if (previous) CFRelease(previous);
}

int hv_winvm_display_size(uint32_t *w, uint32_t *h) {
    os_unfair_lock_lock(&display_lock);
    HvFbDisplay *fb = atomic_load_explicit(&display_fb, memory_order_acquire);
    const uint8_t *px = NULL;
    uint32_t fw = 0, fh = 0, st = 0;
    int result = -1;
    if (fb && fb->gpu) {
        WinRamfb frame;
        if (hv_dev_try_lock(fb->m)) {
            if (hv_virtio_gpu_frame_info(fb->gpu, &frame) == 1) {
                fw = frame.width;
                fh = frame.height;
                result = 0;
            }
            hv_dev_unlock(fb->m);
        } else if (display_width && display_height) {
            fw = display_width;
            fh = display_height;
            result = 0;
        }
    }
    if (result != 0) result = hv_fb_display_get_frame(fb, &px, &fw, &fh, &st);
    if (result == 0) {
        display_width = fw;
        display_height = fh;
    }
    os_unfair_lock_unlock(&display_lock);
    if (result != 0) return -1;
    if (w) *w = fw;
    if (h) *h = fh;
    return 0;
}

uint64_t hv_winvm_display_frames(void) {
    os_unfair_lock_lock(&display_lock);
    HvFbDisplay *fb = atomic_load_explicit(&display_fb, memory_order_acquire);
    uint64_t frames = hv_fb_metal_frames(fb);
    os_unfair_lock_unlock(&display_lock);
    return frames;
}

int hv_winvm_save_png(const char *path) {
    os_unfair_lock_lock(&display_lock);
    HvFbDisplay *fb = atomic_load_explicit(&display_fb, memory_order_acquire);
    void *image = hv_fb_copy_image(fb);
    os_unfair_lock_unlock(&display_lock);
    return hv_fb_write_png(image, path);
}

int hv_winvm_uses_storage_ram(void) { return atomic_load(&storage_ram_active); }
int hv_winvm_metal_gpu_ready(void) { return atomic_load(&metal_gpu_ready); }
void hv_winvm_memory_pressure(void) { atomic_store(&ram_pressure, 1); }

int hv_winvm_gpu_stats(HvVirtioGpuStats *stats) {
    int result = 0;
    os_unfair_lock_lock(&display_lock);
    HvFbDisplay *fb = atomic_load_explicit(&display_fb, memory_order_acquire);
    if (fb && fb->gpu) {
        result = -1;
        if (hv_dev_try_lock(fb->m)) {
            hv_virtio_gpu_get_stats(fb->gpu, stats);
            hv_dev_unlock(fb->m);
            result = 1;
        }
    }
    os_unfair_lock_unlock(&display_lock);
    return result;
}

static void attach_metal_gpu(const char *frameworks) {
    if (!frameworks || !*frameworks || !board.fb) return;
    WinGpuBackend backend;
    char error[256] = {0};
    if (win_gpu_backend_open(&backend, frameworks, error, sizeof error) != 0) {
        fprintf(stderr, "winvm: %s; using RAM framebuffer\n", error);
        return;
    }
    board.fb->gpu = hv_virtio_gpu_create(&m, board.pcie, &backend);
    if (!board.fb->gpu) {
        backend.destroy(backend.opaque);
        fprintf(stderr, "winvm: could not attach VirtIO GPU; using RAM framebuffer\n");
        return;
    }
    atomic_store(&metal_gpu_ready, 1);
}

static void close_boot_files(void) {
    hv_pflash_close(board.flash0);
    hv_pflash_close(board.flash1);
    board.flash0 = board.flash1 = NULL;
    free(board.dtb);
    board.dtb = NULL;
    os_unfair_lock_lock(&disk_lock);
    hv_disk_close(&disk0);
    hv_disk_close(&disk1);
    os_unfair_lock_unlock(&disk_lock);
}

int hv_winvm_create(const HvWinVmConfig *c, char *err, size_t errlen) {
    if (!c || !c->code_fd || !c->vars_fd)
        return fail(err, errlen, "UEFI firmware (code.fd) and NVRAM (vars.fd) are required.");

    uint64_t ram_mb = c->ram_mb ? c->ram_mb : 4096;
    if (ram_mb > UINT64_MAX >> 20) return fail(err, errlen, "Invalid guest RAM size.");
    uint64_t ram_bytes = ram_mb << 20;
    void *ram = c->prealloc_ram;
    if (c->ram_directory) {
        if (win_ram_open(&managed_ram, ram_bytes, c->available_mem_bytes, c->ram_mode,
                         c->ram_directory, err, errlen) != 0) return -1;
        ram = managed_ram.data;
    }
    atomic_store(&metal_gpu_ready, 0);
    atomic_store(&storage_ram_active, managed_ram.file_backed);
    atomic_store(&ram_pressure, 0);
    atomic_store(&ram_io_error, 0);
    atomic_store(&stop_requested, 0);
    const char *error = NULL;
    int machine_started = 0;
    memset(&board, 0, sizeof board);

    HvDisk *d0_ptr = NULL, *d1_ptr = NULL;
    if (c->disk0 && *c->disk0) {
        if (hv_disk_open(&disk0, c->disk0, 0, 0) != 0) {
            error = "Cannot open primary NVMe disk image.";
            goto failed;
        }
        d0_ptr = &disk0;
    }
    if (c->disk1 && *c->disk1) {
        if (hv_disk_open(&disk1, c->disk1, 0, !c->disk1_writable) != 0) {
            error = "Cannot open secondary NVMe disk image.";
            goto failed;
        }
        d1_ptr = &disk1;
    }

    size_t jit = c->jit_bytes ? c->jit_bytes : ((size_t)768 << 20);
    machine_started = 1;
    ncpus = c->ncpus < 1 ? 1 : c->ncpus > HV_MAX_CPUS ? HV_MAX_CPUS : c->ncpus;
    int r = c->jit_rx ? hv_machine_init_jit(&m, c->jit_rx, c->jit_rw, jit, ncpus) : hv_machine_init(&m, jit);
    if (r != 0) {
        error = "Cannot initialize ARM64 JIT region (is JIT active?).";
        goto failed;
    }

#if TARGET_OS_IPHONE
    /* Defer synchronous guest NVMe FLUSH fsyncs on iOS APFS NAND; explicit host checkpoints call hv_disk_sync(). */
    if (!getenv("HV_FLUSH")) hv_knob[HV_K_FLUSH] = 1;
#endif

    m.log = c->log;
    m.stats_interval = c->stats_interval;
    if (getenv("HV_SLOW_MEM")) m.slow_mem = 1;
    m.big_lock_on = ncpus > 1 && getenv("HV_BIG_LOCK") != NULL;

    static const uint8_t mac[6] = {0x02, 0x57, 0x49, 0x4e, 0x00, 0x01};
    if (hv_winvirt_create(&board, &m, cpus, ncpus, ram_bytes, ram, c->code_fd, c->vars_fd,
                          d0_ptr, d1_ptr, mac, c->enable_sound) != 0) {
        error = "Cannot create virtual ARM64 Windows board (insufficient RAM or missing firmware).";
        goto failed;
    }
    attach_metal_gpu(c->gpu_frameworks);
    hv_winvirt_reset_cpu(&board);

    struct sigaction ill = {.sa_flags = SA_SIGINFO | SA_ONSTACK};
    ill.sa_sigaction = on_ill;
    sigaction(SIGILL, &ill, &prior_ill);
    sigaction(SIGBUS, &ill, &prior_bus);
    sigaction(SIGSEGV, &ill, &prior_segv);
    signal(SIGPIPE, SIG_IGN);

    share_on = 0;
    if (c->share_dir && *c->share_dir && c->share_sock && *c->share_sock) {
        if (hv_share_start(c->share_dir, c->share_sock, NULL) == 0) {
            hv_net_set_share_socket(c->share_sock);
            share_on = 1;
        }
    }
    if (board.net && !c->no_net) {
        if (hv_net_attach(&m, board.net) == 0) net_on = 1;
        else fprintf(stderr, "winvm: user-mode SLIRP networking unavailable\n");
    }
    if (board.hda && c->enable_sound) hv_audio_attach_hda(board.hda);
    board.poll = board_poll;

    os_unfair_lock_lock(&display_lock);
    display_width = display_height = 0;
    if (display_layer_set && board.fb) hv_fb_metal_set_layer(board.fb, (void *)display_layer);
    atomic_store_explicit(&display_fb, board.fb, memory_order_release);
    os_unfair_lock_unlock(&display_lock);
    os_unfair_lock_lock(&control_lock);
    guest_active = 1;
    os_unfair_lock_unlock(&control_lock);

    return 0;

failed:
    close_boot_files();
    if (machine_started) hv_machine_free(&m);
    win_ram_close(&managed_ram);
    atomic_store(&storage_ram_active, 0);
    return fail(err, errlen, error);
}

static void *kicker_thread(void *unused) {
    (void)unused;
    while (!atomic_load_explicit(&stop_requested, memory_order_relaxed)) {
#if TARGET_OS_IPHONE
        usleep(2500);
#else
        usleep(1000);
#endif
        hv_machine_kick_all(&m);
    }
    return NULL;
}

static void *ram_writer_thread(void *unused) {
    (void)unused;
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    while (!atomic_load(&stop_requested)) {
        size_t budget = atomic_exchange(&ram_pressure, 0) ? (128u << 20) : (16u << 20);
        if (win_ram_writeback(&managed_ram, budget) != 0) {
            fprintf(stderr, "winvm: guest RAM writeback: %s\n", strerror(errno));
            atomic_store(&ram_io_error, 1);
            hv_winvm_stop();
            break;
        }
        usleep(250000);
    }
    return NULL;
}

static void *secondary_thread(void *arg) {
    HvCpu *c = arg;
    prepare_cpu_thread();
    int r = hv_run(c);
    if (!c->halted) {
        fprintf(stderr, "winvm: cpu %u stopped (%s) at pc=%llx el=%u\n",
                c->index, hv_winvm_reason_name(r), (unsigned long long)c->pc, c->el);
    }
    return NULL;
}

static int spawn_secondaries(void) {
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 8u << 20);
    for (int i = 1; i < ncpus; i++) {
        int error = pthread_create(&sec_threads[i], &attr, secondary_thread, &cpus[i]);
        if (error) {
            sec_threads[i] = 0;
            fprintf(stderr, "winvm: cannot start vCPU %d: %s\n", i, strerror(error));
            pthread_attr_destroy(&attr);
            return WINVM_CPU_START_FAILED;
        }
    }
    pthread_attr_destroy(&attr);
    return 0;
}

static void join_secondaries(void) {
    for (int i = 1; i < ncpus; i++) {
        cpus[i].halted = 1;
        hv_cpu_wake(&cpus[i]);
    }
    hv_machine_kick_all(&m);
    for (int i = 1; i < ncpus; i++) {
        if (sec_threads[i]) {
            pthread_join(sec_threads[i], NULL);
            sec_threads[i] = 0;
        }
    }
}

void hv_winvm_flush_disks(void) {
    os_unfair_lock_lock(&disk_lock);
    if (disk0.fd >= 0) hv_disk_sync(&disk0);
    if (disk1.fd >= 0 && !disk1.readonly) hv_disk_sync(&disk1);
    os_unfair_lock_unlock(&disk_lock);
}

int hv_winvm_run_cpu0(void) {
    prepare_cpu_thread();
    for (;;) {
        /* PSCI CPU_ON waits for each advertised secondary to park. Never
           start the guest if a requested thread could not be created. */
        if (spawn_secondaries() != 0) {
            join_secondaries();
            return WINVM_CPU_START_FAILED;
        }
        int r = hv_run(&cpus[0]);
        hv_winvm_flush_disks();
        /* PSCI SYSTEM_RESET sets halted == 2: perform warm reboot without tearing down RAM/JIT! */
        if (cpus[0].halted == 2 && !atomic_load(&stop_requested)) {
            fprintf(stderr, "winvm: guest requested PSCI SYSTEM_RESET — rebooting...\n");
            join_secondaries();
            /* Reset GIC, ITS, PCIe, and pflash state for warm reboot */
            if (board.gic) {
                pthread_mutex_lock(&board.gic->mu);
                board.gic->ctlr = 0;
                memset(board.gic->enabled, 0, sizeof board.gic->enabled);
                memset(board.gic->latch, 0, sizeof board.gic->latch);
                memset(board.gic->level, 0, sizeof board.gic->level);
                memset(board.gic->active, 0, sizeof board.gic->active);
                memset(board.gic->spi_on, 0, sizeof board.gic->spi_on);
                for (int c = 0; c < HV_MAX_CPUS; c++) {
                    memset(&board.gic->cpu[c], 0, sizeof board.gic->cpu[c]);
                    board.gic->cpu[c].waker = 6;
                    for (int q = 0; q < 16; q++) board.gic->cpu[c].edge[q] = 1;
                    m.percpu[c].irq_line = 0;
                    m.percpu[c].fiq_line = 0;
                }
                pthread_mutex_unlock(&board.gic->mu);
            }
            hv_gicv3_its_reset(board.its);
            hv_pcie_reset(board.pcie);
            if (board.flash1) {
                board.flash1->cmd = 0xff;
                board.flash1->wcycle = 0;
                board.flash1->status = 0x80;
            }
            if (board.fb) {
                pthread_mutex_lock(&board.fb->mu);
                board.fb->active = 0;
                pthread_mutex_unlock(&board.fb->mu);
                hv_dev_lock(&m);
                hv_virtio_gpu_reset(board.fb->gpu);
                hv_dev_unlock(&m);
            }
            hv_winvirt_reset_cpu(&board);
            m.flush_pending = 1;
            continue;
        }
        return r;
    }
}

static void finish_cpu0(int reason) {
    atomic_store(&stop_requested, 1);
    join_secondaries();
    if (kicker) {
        pthread_join(kicker, NULL);
        kicker = 0;
    }
    if (ram_writer) {
        pthread_join(ram_writer, NULL);
        ram_writer = 0;
    }
#if TARGET_OS_IPHONE
    if (net_on) {
        hv_net_detach();
        net_on = 0;
    }
    hv_audio_shutdown();
    os_unfair_lock_lock(&display_lock);
    atomic_store_explicit(&display_fb, NULL, memory_order_release);
    if (board.fb) {
        hv_fb_metal_stop(board.fb);
        hv_virtio_gpu_destroy_metal(board.fb->gpu);
        pthread_mutex_destroy(&board.fb->mu);
        free(board.fb);
        board.fb = NULL;
    }
    atomic_store(&metal_gpu_ready, 0);
    os_unfair_lock_unlock(&display_lock);
    os_unfair_lock_lock(&control_lock);
    guest_active = 0;
    close_boot_files();
    hv_machine_free(&m);
    win_ram_close(&managed_ram);
    atomic_store(&storage_ram_active, 0);
    sigaction(SIGILL, &prior_ill, NULL);
    sigaction(SIGBUS, &prior_bus, NULL);
    sigaction(SIGSEGV, &prior_segv, NULL);
    os_unfair_lock_unlock(&control_lock);
#endif
    if (exit_cb) exit_cb(atomic_load(&ram_io_error) ? -1 : reason);
}

static void *cpu0_thread(void *unused) {
    (void)unused;
    finish_cpu0(hv_winvm_run_cpu0());
    return NULL;
}

void hv_winvm_start(int spawn_cpu0, void (*on_exit)(int reason)) {
    exit_cb = on_exit;
    if (pthread_create(&kicker, NULL, kicker_thread, NULL) != 0) kicker = 0;
    if (managed_ram.file_backed && pthread_create(&ram_writer, NULL, ram_writer_thread, NULL) != 0) {
        ram_writer = 0;
        fprintf(stderr, "winvm: background RAM writeback unavailable\n");
    }
    if (spawn_cpu0) {
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setstacksize(&attr, 8u << 20);
        pthread_t ct;
        int started = pthread_create(&ct, &attr, cpu0_thread, NULL);
        pthread_attr_destroy(&attr);
        if (started == 0) pthread_detach(ct);
        else finish_cpu0(WINVM_CPU_START_FAILED);
    } else if (kicker) {
        pthread_detach(kicker);
        kicker = 0;
    }
}

void hv_winvm_stop(void) {
    os_unfair_lock_lock(&control_lock);
    if (!guest_active || atomic_exchange(&stop_requested, 1)) {
        os_unfair_lock_unlock(&control_lock);
        return;
    }
#if !TARGET_OS_IPHONE
    hv_audio_shutdown();
#endif
    for (int i = 0; i < ncpus; i++) cpus[i].halted = 3;
    hv_machine_kick_all(&m);
    for (int i = 0; i < ncpus; i++) hv_cpu_wake(&cpus[i]);
    hv_winvm_flush_disks();
    os_unfair_lock_unlock(&control_lock);
}

void hv_winvm_power_button(void) {
    os_unfair_lock_lock(&control_lock);
    if (guest_active) hv_winvirt_power_button(&board);
    os_unfair_lock_unlock(&control_lock);
}

void hv_winvm_key_hid(uint8_t usage, int down) {
    os_unfair_lock_lock(&control_lock);
    if (guest_active && board.usb) hv_xhci_key(board.usb, usage, down);
    os_unfair_lock_unlock(&control_lock);
}

void hv_winvm_key_linux(uint16_t code, int down) {
    os_unfair_lock_lock(&control_lock);
    if (guest_active && board.usb) hv_xhci_key_linux(board.usb, code, down);
    os_unfair_lock_unlock(&control_lock);
}

void hv_winvm_tablet(double x_norm, double y_norm, uint8_t buttons, int8_t wheel) {
    if (x_norm < 0.0) x_norm = 0.0;
    if (x_norm > 1.0) x_norm = 1.0;
    if (y_norm < 0.0) y_norm = 0.0;
    if (y_norm > 1.0) y_norm = 1.0;
    int ax = (int)(x_norm * 32767.0 + 0.5);
    int ay = (int)(y_norm * 32767.0 + 0.5);
    os_unfair_lock_lock(&control_lock);
    if (guest_active && board.usb) hv_xhci_tablet(board.usb, ax, ay, buttons, wheel);
    os_unfair_lock_unlock(&control_lock);
}

void hv_winvm_send_ctrl_alt_del(void) {
    os_unfair_lock_lock(&control_lock);
    if (guest_active && board.usb) {
        /* Left Ctrl (0xe0), Left Alt (0xe2), Delete (0x4c) */
        hv_xhci_key(board.usb, 0xe0, 1);
        hv_xhci_key(board.usb, 0xe2, 1);
        hv_xhci_key(board.usb, 0x4c, 1);
        hv_xhci_key(board.usb, 0x4c, 0);
        hv_xhci_key(board.usb, 0xe2, 0);
        hv_xhci_key(board.usb, 0xe0, 0);
    }
    os_unfair_lock_unlock(&control_lock);
}

void hv_winvm_usb_stats(int *kbd_ready, int *tab_ready, uint64_t *delivered) {
    /* A diagnostic sample must not wait for a guest USB transfer or block UI updates. */
    if (kbd_ready) *kbd_ready = 0;
    if (tab_ready) *tab_ready = 0;
    if (delivered) *delivered = 0;
    if (!os_unfair_lock_trylock(&control_lock)) return;
    HvXhci *x = guest_active ? board.usb : NULL;
    if (!x || pthread_mutex_trylock(&x->mu) != 0) {
        os_unfair_lock_unlock(&control_lock);
        return;
    }
    int ks = x->kbd_slot;
    int ts = x->tab_slot;
    if (kbd_ready) *kbd_ready = (ks >= 1 && ks <= HV_XHCI_SLOTS && x->slots[ks].ep_running[3]) ? 1 : 0;
    if (tab_ready) *tab_ready = (ts >= 1 && ts <= HV_XHCI_SLOTS && x->slots[ts].ep_running[3]) ? 1 : 0;
    if (delivered) *delivered = x->delivered;
    pthread_mutex_unlock(&x->mu);
    os_unfair_lock_unlock(&control_lock);
}

void hv_winvm_engine_stats(uint64_t *jit_used_bytes, uint64_t *jit_cap_bytes,
                           uint64_t *jit_full_flushes, uint64_t *wfi_ticks) {
    os_unfair_lock_lock(&control_lock);
    if (jit_used_bytes) *jit_used_bytes = guest_active ? (uint64_t)m.jit.used * 4ull : 0;
    if (jit_cap_bytes) *jit_cap_bytes = guest_active ? (uint64_t)m.jit.capacity * 4ull : 0;
    if (jit_full_flushes) *jit_full_flushes = guest_active ? m.stats.flush_full : 0;
    if (wfi_ticks) *wfi_ticks = guest_active ? __atomic_load_n(&m.stats.wfi_ticks, __ATOMIC_RELAXED) : 0;
    os_unfair_lock_unlock(&control_lock);
}
