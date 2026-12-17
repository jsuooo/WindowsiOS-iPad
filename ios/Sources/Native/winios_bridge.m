/* SPDX-License-Identifier: GPL-2.0-or-later */
#import "winios_bridge.h"

#include "hvsparse.h"
#include "guest_cpu.h"
#include "share.h"
#include "winios_jit.h"
#include "winvm.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#include <errno.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sys/stat.h>

static WinIOSBridge *s_shared_bridge = nil;
static NSString *const kReadyToBoot = @"Ready to boot Windows";
static NSString *const kGuestMemoryMode = @"winios.guestMemoryMode";
static NSString *const kGuestMemoryMB = @"winios.guestMemoryMB";
static NSString *const kGuestCPUCount = @"winios.guestCPUCount";
static NSString *const kDirect3DEnabled = @"winios.direct3DEnabled";
static NSString *const kGameDisk = @"windows-games.img";
static NSString *const kGameArchive = @"windows-games.hvsparse";
static const NSInteger kDefaultGuestMemoryMB = 4096;
static const NSInteger kMinimumGuestMemoryMB = 2048;

static BOOL regularFileAtPath(NSString *path, unsigned long long minBytes) {
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    return [attributes[NSFileType] isEqualToString:NSFileTypeRegular] && attributes.fileSize >= minBytes;
}

@interface WinIOSBridge () {
    atomic_bool _vmRunning;
    BOOL _starting;
    BOOL _unpacking;
    BOOL _reportedMissingBootFiles;
    double _unpackProgress;
    dispatch_queue_t _diagQueue;
    dispatch_queue_t _checkpointQueue;
    atomic_bool _checkpointPending;
    dispatch_source_t _diagTimer;
    CFAbsoluteTime _bootStartTime;
    uint64_t _configuredRamMB;
    int _configuredCPUs;
    CAMetalLayer *__weak _pendingLayer;
    uint64_t _diagTickCount;
    uint64_t _lastScreenshotFrames;
    uint64_t _lastMachTicks;
    uint64_t _lastWfiTicks;
    double _lastWfiIdlePct;
    uint64_t _lastReportedFrames;
    double _lastReportedUptime;
    uint64_t _gameDiskBytes;

    os_unfair_lock _metricsLock;
    CGSize _screenSizePts;
    CGFloat _screenScale;
    NSInteger _hingeStatus;
    double _hingeAngleDegrees;
}
@property (atomic, copy) NSString *bootStatus;
- (void)handleVMExitWithReason:(NSString *)reason;
- (void)updateUnpackProgress:(double)frac;
- (NSArray<NSString *> *)missingBootFilesInDirectory:(NSString *)dir;
- (void)reportBootStatus:(NSString *)status;
- (void)finishStartingVMWithLayer:(nullable CAMetalLayer *)initialLayer;
- (void)unpackDisk:(NSString *)archive to:(NSString *)disk inDirectory:(NSString *)dir;
- (void)startDiagTimer;
- (void)stopDiagTimer;
@end

static void vm_exit_trampoline(int reason) {
    @autoreleasepool {
        NSString *r = [NSString stringWithUTF8String:hv_winvm_reason_name(reason)];
        dispatch_async(dispatch_get_main_queue(), ^{
            [s_shared_bridge handleVMExitWithReason:r];
        });
    }
}

typedef struct UnpackCtx {
    __unsafe_unretained WinIOSBridge *bridge;
    CFAbsoluteTime lastUpdate;
} UnpackCtx;

static void unpack_progress_cb(uint64_t done, uint64_t total, void *opaque) {
    UnpackCtx *ctx = (UnpackCtx *)opaque;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (done < total && now - ctx->lastUpdate < 0.2) return;
    ctx->lastUpdate = now;
    double frac = total ? (double)done / (double)total : 0.0;
    WinIOSBridge *b = ctx->bridge;
    dispatch_async(dispatch_get_main_queue(), ^{
        [b updateUnpackProgress:frac];
    });
}

@implementation WinIOSBridge

+ (NSInteger)minimumGuestMemoryMB { return kMinimumGuestMemoryMB; }
+ (NSInteger)maximumGuestMemoryMB { return WIN_RAM_MAX_MIB; }
+ (NSInteger)maximumGuestCPUCount { return win_cpu_limit(NSProcessInfo.processInfo.activeProcessorCount); }

+ (WinIOSBridge *)shared {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_shared_bridge = [[WinIOSBridge alloc] init];
    });
    return s_shared_bridge;
}

- (instancetype)init {
    if ((self = [super init])) {
        _bootStatus = kReadyToBoot;
        atomic_init(&_vmRunning, false);
        _metricsLock = OS_UNFAIR_LOCK_INIT;
        _screenSizePts = CGSizeZero;
        _screenScale = 3.0;
        _hingeStatus = 0;
        _hingeAngleDegrees = -1.0;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        BOOL safariDefault = ([ud objectForKey:@"winios.safariOAuthV2"] == nil) ? YES : [ud boolForKey:@"winios.safariOAuthV2"];
        hv_share_set_url_handler_enabled(safariDefault ? 1 : 0);
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _diagQueue = dispatch_queue_create("me.ammaar.windowsios.diag", attr);
        _checkpointQueue = dispatch_queue_create("me.ammaar.windowsios.checkpoint", attr);
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(onAppBackgroundOrTerminate:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(onAppBackgroundOrTerminate:) name:UIApplicationWillTerminateNotification object:nil];
        [nc addObserver:self selector:@selector(onAudioInterruption:) name:AVAudioSessionInterruptionNotification object:nil];
        [nc addObserver:self selector:@selector(onMemoryWarning:) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    }
    return self;
}

- (void)configureAudioSessionAndMicPermission {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionCategoryOptions opts = AVAudioSessionCategoryOptionDefaultToSpeaker |
                                         AVAudioSessionCategoryOptionAllowBluetooth |
                                         AVAudioSessionCategoryOptionAllowBluetoothA2DP |
                                         AVAudioSessionCategoryOptionMixWithOthers;
    NSError *err = nil;
    if (![session setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeDefault options:opts error:&err]) {
        /* Fallback to Playback if PlayAndRecord temporarily rejected before permission */
        [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    }
    [session setPreferredSampleRate:48000.0 error:nil];
    [session setPreferredIOBufferDuration:0.010 error:nil];
    [session setActive:YES error:nil];

    if (@available(iOS 17.0, *)) {
        [AVAudioApplication requestRecordPermissionWithCompletionHandler:^(BOOL granted) {
            if (granted) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    AVAudioSession *s = [AVAudioSession sharedInstance];
                    [s setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeDefault options:opts error:nil];
                    [s setActive:YES error:nil];
                });
            }
        }];
    }
}

- (void)onAudioInterruption:(NSNotification *)note {
    NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (typeNum && typeNum.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) {
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
    }
}

- (void)onAppBackgroundOrTerminate:(NSNotification *)note {
    (void)note;
    if (_vmRunning) {
        dispatch_async(_diagQueue, ^{
            hv_winvm_flush_disks();
        });
    }
}

- (void)notifyChanged {
    if ([NSThread isMainThread]) {
        if (self.onStateChanged) self.onStateChanged();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.onStateChanged) self.onStateChanged();
        });
    }
}

- (void)updateScreenSize:(CGSize)size scale:(CGFloat)scale {
    os_unfair_lock_lock(&_metricsLock);
    _screenSizePts = size;
    if (scale > 0.0) _screenScale = scale;
    os_unfair_lock_unlock(&_metricsLock);
}

- (void)updateHingeStatus:(NSInteger)status angleDegrees:(double)angleDegrees {
    os_unfair_lock_lock(&_metricsLock);
    _hingeStatus = status;
    _hingeAngleDegrees = angleDegrees;
    os_unfair_lock_unlock(&_metricsLock);
}

- (void)installTrapGuard {
    winios_jit_install_trap_handler();
    [[UIApplication sharedApplication] setIdleTimerDisabled:YES];
    [self configureAudioSessionAndMicPermission];
    UIScreen *mainScreen = [UIScreen mainScreen];
    [self updateScreenSize:mainScreen.bounds.size scale:mainScreen.scale];
    [self notifyChanged];
}

- (BOOL)tryAcquireJIT:(BOOL)detachAfter {
    BOOL isPad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    BOOL ok = winios_jit_acquire(WINIOS_JIT_DEFAULT_BYTES, detachAfter, !isPad);
    dispatch_async(_diagQueue, ^{
        [self writeDiagnosticsSnapshot];
    });
    [self notifyChanged];
    return ok;
}

- (BOOL)isJITLive {
    return winios_jit_is_live();
}

- (BOOL)isDebuggerAttached {
    return winios_jit_is_debugger_attached();
}

- (BOOL)isVMRunning {
    return _vmRunning;
}

- (BOOL)isStarting {
    return _starting;
}

- (BOOL)isUnpacking {
    return _unpacking;
}

- (double)unpackProgress {
    return _unpackProgress;
}

- (NSString *)jitStatusText {
    return [NSString stringWithUTF8String:winios_jit_status_text()];
}

- (NSString *)vmStatusText {
    return self.bootStatus;
}

- (uint32_t)framebufferWidth {
    return (uint32_t)self.framebufferSize.width;
}

- (uint32_t)framebufferHeight {
    return (uint32_t)self.framebufferSize.height;
}

- (CGSize)framebufferSize {
    uint32_t w = 0, h = 0;
    if (_vmRunning && hv_winvm_display_size(&w, &h) == 0) return CGSizeMake(w, h);
    return CGSizeZero;
}

- (uint64_t)presentedFrames {
    return _vmRunning ? hv_winvm_display_frames() : 0;
}

- (uint64_t)availableMemoryMB {
    return (uint64_t)(winios_available_memory_bytes() >> 20);
}

- (uint64_t)runningGuestMemoryMB {
    return _vmRunning ? _configuredRamMB : 0;
}

- (BOOL)usbKeyboardReady {
    if (!_vmRunning) return NO;
    int kr = 0;
    hv_winvm_usb_stats(&kr, NULL, NULL);
    return kr != 0;
}

- (BOOL)usbTabletReady {
    if (!_vmRunning) return NO;
    int tr = 0;
    hv_winvm_usb_stats(NULL, &tr, NULL);
    return tr != 0;
}

- (uint64_t)usbEventsDelivered {
    if (!_vmRunning) return 0;
    uint64_t d = 0;
    hv_winvm_usb_stats(NULL, NULL, &d);
    return d;
}

- (NSString *)documentsPath {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
}

- (NSString *)machineDirectory {
    NSString *docs = [self documentsPath];
    NSString *win11Dir = [docs stringByAppendingPathComponent:@"Machines/Win11"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![self missingBootFilesInDirectory:win11Dir].count) {
        return win11Dir;
    }
    if (![self missingBootFilesInDirectory:docs].count) {
        return docs;
    }
    [fm createDirectoryAtPath:win11Dir withIntermediateDirectories:YES attributes:nil error:nil];
    return win11Dir;
}

- (BOOL)hasRawDiskImageAt:(NSString *)dir {
    return regularFileAtPath([dir stringByAppendingPathComponent:@"windows11.img"], 64ull << 20);
}

- (NSArray<NSString *> *)missingBootFilesInDirectory:(NSString *)dir {
    NSMutableArray<NSString *> *missing = [NSMutableArray array];
    for (NSString *name in @[@"code.fd", @"vars.fd"]) {
        if (!regularFileAtPath([dir stringByAppendingPathComponent:name], 1)) {
            [missing addObject:name];
        }
    }
    if (![self hasRawDiskImageAt:dir] &&
        !regularFileAtPath([dir stringByAppendingPathComponent:@"windows11.hvsparse"], 32)) {
        [missing addObject:@"windows11.img (or windows11.hvsparse)"];
    }
    return missing;
}

- (BOOL)hasProvisionedMachine {
    return [self missingBootFilesInDirectory:[self machineDirectory]].count == 0;
}

- (BOOL)checkBootFilesInDirectory:(NSString *)dir {
    NSArray<NSString *> *missing = [self missingBootFilesInDirectory:dir];
    if (missing.count) {
        NSString *appName = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: @"WindowsiOS";
        NSString *message = [NSString stringWithFormat:
            @"In the Files app, add %@ to %@/Machines/Win11, then tap Boot Windows 11.",
            [missing componentsJoinedByString:@", "], appName];
        _reportedMissingBootFiles = YES;
        if (![self.bootStatus isEqualToString:message]) [self reportBootStatus:message];
        return NO;
    }
    if (_reportedMissingBootFiles) {
        _reportedMissingBootFiles = NO;
        [self reportBootStatus:kReadyToBoot];
    }
    return YES;
}

- (BOOL)refreshBootFilesStatus {
    return [self checkBootFilesInDirectory:[self machineDirectory]];
}

- (void)updateUnpackProgress:(double)frac {
    if (!_unpacking) return;
    _unpackProgress = frac;
    if (frac >= 1.0) {
        [self reportBootStatus:@"Saving the Windows 11 disk…"];
    } else {
        // Keep frequent progress updates in memory while APFS writes the disk image.
        self.bootStatus = [NSString stringWithFormat:@"Preparing virtual disk (%d%%)…", (int)(frac * 100.0)];
        [self notifyChanged];
    }
}

- (void)reportBootStatus:(NSString *)status {
    self.bootStatus = status;
    dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
    [self notifyChanged];
}

- (void)bindMetalLayer:(nullable CAMetalLayer *)layer {
    _pendingLayer = layer;
    if (_vmRunning) {
        hv_winvm_set_display_layer((__bridge void *)layer);
    }
}

- (void)unbindMetalLayer:(CAMetalLayer *)layer {
    if (_pendingLayer == layer) [self bindMetalLayer:nil];
}

- (void)onMemoryWarning:(NSNotification *)notification {
    (void)notification;
    hv_winvm_memory_pressure();
}

- (WinIOSGuestMemoryMode)guestMemoryMode {
    NSInteger mode = [[NSUserDefaults standardUserDefaults] integerForKey:kGuestMemoryMode];
    if (mode == WinIOSGuestMemoryModePhysical || mode == WinIOSGuestMemoryModeStorage) {
        return (WinIOSGuestMemoryMode)mode;
    }
    return WinIOSGuestMemoryModeAutomatic;
}

- (void)setGuestMemoryMode:(WinIOSGuestMemoryMode)mode {
    [[NSUserDefaults standardUserDefaults] setInteger:mode forKey:kGuestMemoryMode];
}

- (NSInteger)guestCPUCount {
    NSInteger value = [[NSUserDefaults standardUserDefaults] integerForKey:kGuestCPUCount];
    return win_cpu_count(value, NSProcessInfo.processInfo.activeProcessorCount);
}

- (void)setGuestCPUCount:(NSInteger)value {
    if (value < WIN_CPU_MIN || value > WinIOSBridge.maximumGuestCPUCount) return;
    [[NSUserDefaults standardUserDefaults] setInteger:value forKey:kGuestCPUCount];
}

- (NSInteger)guestMemoryMB {
    NSInteger value = [[NSUserDefaults standardUserDefaults] integerForKey:kGuestMemoryMB];
    if (value < kMinimumGuestMemoryMB || value > WIN_RAM_MAX_MIB) return kDefaultGuestMemoryMB;
    return value;
}

- (void)setGuestMemoryMB:(NSInteger)value {
    if (value < kMinimumGuestMemoryMB || value > WIN_RAM_MAX_MIB) return;
    [[NSUserDefaults standardUserDefaults] setInteger:value forKey:kGuestMemoryMB];
}

- (BOOL)direct3DEnabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kDirect3DEnabled];
}

- (void)setDirect3DEnabled:(BOOL)enabled {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kDirect3DEnabled];
}

- (BOOL)direct3DRuntimeInstalled {
    NSString *frameworks = NSBundle.mainBundle.privateFrameworksPath;
    return frameworks && [[NSFileManager defaultManager] fileExistsAtPath:
        [frameworks stringByAppendingPathComponent:@"virglrenderer.1.framework/virglrenderer.1"]];
}

- (void)prepareAndStartWithLayer:(nullable CAMetalLayer *)layer {
    if (layer) _pendingLayer = layer;
    if (_vmRunning || _starting || _unpacking) return;

    NSString *dir = [self machineDirectory];
    if (![self checkBootFilesInDirectory:dir]) return;

    if (!self.isJITLive) {
        [self tryAcquireJIT:YES];
        if (!self.isJITLive) {
            [self reportBootStatus:@"JIT is required. Tap Enable JIT to open StikDebug, then return to WindowsiOS."];
            return;
        }
    }

    if (![self hasRawDiskImageAt:dir]) {
        [self unpackDisk:@"windows11.hvsparse" to:@"windows11.img" inDirectory:dir];
        return;
    }
    NSFileManager *files = [NSFileManager defaultManager];
    if (![files fileExistsAtPath:[dir stringByAppendingPathComponent:kGameDisk]] &&
        regularFileAtPath([dir stringByAppendingPathComponent:kGameArchive], 32)) {
        [self unpackDisk:kGameArchive to:kGameDisk inDirectory:dir];
        return;
    }

    [self startConfiguredVMInDirectory:dir];
}

- (void)unpackDisk:(NSString *)archive to:(NSString *)disk inDirectory:(NSString *)dir {
    _unpacking = YES;
    _unpackProgress = 0.0;
    [self reportBootStatus:[NSString stringWithFormat:@"Preparing %@…", disk]];
    NSString *src = [dir stringByAppendingPathComponent:archive];
    NSString *dst = [dir stringByAppendingPathComponent:disk];
    NSString *tmpDst = [dst stringByAppendingString:@".unpacking"];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        unlink(tmpDst.fileSystemRepresentation);
        UnpackCtx ctx = {.bridge = self, .lastUpdate = 0};
        int rc = hv_sparse_unpack(src.fileSystemRepresentation, tmpDst.fileSystemRepresentation,
                                  unpack_progress_cb, &ctx);
        NSString *error = nil;
        if (rc != 0 || !regularFileAtPath(tmpDst, 64ull << 20)) {
            error = [NSString stringWithFormat:@"Could not unpack %@. Check the copy and iPad storage.", archive];
        } else if (renamex_np(tmpDst.fileSystemRepresentation, dst.fileSystemRepresentation, RENAME_EXCL) != 0) {
            error = [NSString stringWithFormat:@"Could not save %@ (%s).", disk, strerror(errno)];
        }
        if (error) unlink(tmpDst.fileSystemRepresentation);
        else unlink(src.fileSystemRepresentation);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_unpacking = NO;
            if (error) [self reportBootStatus:error];
            else [self prepareAndStartWithLayer:self->_pendingLayer];
        });
    });
}

- (void)startConfiguredVMInDirectory:(NSString *)dir {
    if (_vmRunning || _starting) return;
    [self configureAudioSessionAndMicPermission];

    WinIosDualMapping jit = winios_jit_mapping();
    if (!jit.rx_addr || !jit.rw_addr) {
        [self reportBootStatus:@"Could not start Windows. The JIT region is unavailable."];
        return;
    }

    BOOL isPad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    uint64_t available = winios_available_memory_bytes();
    uint64_t preallocBytes = 0;
    void *preallocRam = NULL;
    uint64_t ramMB;
    int ramMode = WIN_RAM_AUTO;
    if (isPad) {
        ramMB = (uint64_t)self.guestMemoryMB;
        if (self.guestMemoryMode == WinIOSGuestMemoryModePhysical) ramMode = WIN_RAM_PHYSICAL;
        if (self.guestMemoryMode == WinIOSGuestMemoryModeStorage) ramMode = WIN_RAM_FILE;
    } else {
        NSString *ramBacking = [NSTemporaryDirectory() stringByAppendingPathComponent:@"win11_guest_ram.bin"];
        setenv("HV_RAM_FILE", ramBacking.fileSystemRepresentation, 1);
        preallocRam = winios_jit_guest_ram(&preallocBytes);
        uint64_t availMB = available >> 20;
        ramMB = 3072;
        if (preallocRam && preallocBytes >= (1024ull << 20)) ramMB = preallocBytes >> 20;
        else if (availMB >= 5000) ramMB = 4096;
        else if (availMB >= 4200) ramMB = 3584;
        else if (availMB < 3400 && availMB > 1800) ramMB = (availMB - 768) & ~127ull;
        else if (availMB <= 1800) ramMB = 2048;
    }

    NSString *sharedDir = [[self documentsPath] stringByAppendingPathComponent:@"Shared"];
    [[NSFileManager defaultManager] createDirectoryAtPath:sharedDir withIntermediateDirectories:YES attributes:nil error:nil];
    /* Keep AF_UNIX sun_path well under Darwin's 104-byte limit (~82 bytes vs 106 bytes) */
    NSString *rawTmp = [NSTemporaryDirectory() stringByReplacingOccurrencesOfString:@"/private/var/" withString:@"/var/"];
    NSString *shareSock = [rawTmp stringByAppendingPathComponent:@"s"];
    NSString *codePath = [dir stringByAppendingPathComponent:@"code.fd"];
    NSString *varsPath = [dir stringByAppendingPathComponent:@"vars.fd"];
    NSString *diskPath = [dir stringByAppendingPathComponent:@"windows11.img"];
    NSString *gameDiskPath = [dir stringByAppendingPathComponent:kGameDisk];
    _gameDiskBytes = 0;
    if (regularFileAtPath(gameDiskPath, 64ull << 20)) {
        _gameDiskBytes = [[[NSFileManager defaultManager] attributesOfItemAtPath:gameDiskPath error:nil] fileSize];
    } else {
        gameDiskPath = nil;
    }
    NSString *ramDirectory = isPad ? NSTemporaryDirectory() : nil;
    NSString *frameworks = self.direct3DEnabled && self.direct3DRuntimeInstalled ?
        NSBundle.mainBundle.privateFrameworksPath : nil;

    _configuredRamMB = ramMB;
    _configuredCPUs = isPad ? (int)self.guestCPUCount : WIN_CPU_DEFAULT;
    const int cpuCount = _configuredCPUs;
    CAMetalLayer *initialLayer = _pendingLayer;
    hv_winvm_set_display_layer((__bridge void *)initialLayer);
    _starting = YES;
    [self reportBootStatus:@"Starting Windows 11… Preparing guest memory and devices."];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        HvWinVmConfig cfg = {
            .code_fd = codePath.fileSystemRepresentation,
            .vars_fd = varsPath.fileSystemRepresentation,
            .disk0 = diskPath.fileSystemRepresentation,
            .disk1 = gameDiskPath.fileSystemRepresentation,
            .share_dir = sharedDir.fileSystemRepresentation,
            .share_sock = shareSock.fileSystemRepresentation,
            .ncpus = cpuCount,
            .ram_mb = ramMB,
            .jit_bytes = jit.size,
            .jit_rx = jit.rx_addr,
            .jit_rw = jit.rw_addr,
            .prealloc_ram = preallocRam,
            .enable_sound = 1,
            .ram_directory = ramDirectory.fileSystemRepresentation,
            .available_mem_bytes = available,
            .ram_mode = ramMode,
            .gpu_frameworks = frameworks.fileSystemRepresentation,
            .disk1_writable = 1,
        };
        char details[512] = {0};
        BOOL created = hv_winvm_create(&cfg, details, sizeof details) == 0;
        NSString *error = created ? nil : [NSString stringWithFormat:@"Could not start Windows. %s", details];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_starting = NO;
            if (error) [self reportBootStatus:error];
            else [self finishStartingVMWithLayer:initialLayer];
        });
    });
}

- (void)finishStartingVMWithLayer:(nullable CAMetalLayer *)initialLayer {
    CAMetalLayer *layer = _pendingLayer;
    if (layer != initialLayer) {
        hv_winvm_set_display_layer((__bridge void *)layer);
    }

    _vmRunning = YES;
    _bootStartTime = CFAbsoluteTimeGetCurrent();
    _diagTickCount = 0;
    _lastScreenshotFrames = 0;
    _lastMachTicks = mach_absolute_time();
    _lastWfiTicks = 0;
    _lastWfiIdlePct = 0.0;
    _lastReportedFrames = 0;
    _lastReportedUptime = 0.0;
    NSString *ramSource = hv_winvm_uses_storage_ram() ? @"storage-backed RAM" : @"RAM";
    NSString *graphics = hv_winvm_metal_gpu_ready() ? @"VirtIO GPU / DXMT" : @"Metal framebuffer";
    [[UIApplication sharedApplication] setIdleTimerDisabled:YES];

    hv_winvm_start(1, vm_exit_trampoline);

    [self startDiagTimer];
    [self reportBootStatus:[NSString stringWithFormat:@"Windows 11 ARM64 · %d vCPUs · %llu MiB %@ · %@",
                            _configuredCPUs, _configuredRamMB, ramSource, graphics]];
}

- (void)startDiagTimer {
    [self stopDiagTimer];
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _diagQueue);
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                              8ull * NSEC_PER_SEC,
                              1ull * NSEC_PER_SEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf onDiagTickBackground];
    });
    _diagTimer = timer;
    dispatch_resume(timer);
}

- (void)stopDiagTimer {
    if (_diagTimer) {
        dispatch_source_cancel(_diagTimer);
        _diagTimer = nil;
    }
}

- (void)onDiagTickBackground {
    _diagTickCount++;
    [self writeDiagnosticsSnapshot];
    if (_vmRunning) {
        if ((_diagTickCount % 4u) == 0u && !atomic_exchange(&_checkpointPending, true)) {
            dispatch_async(_checkpointQueue, ^{
                hv_winvm_flush_disks();
                atomic_store(&self->_checkpointPending, false);
            });
        }
        double uptime = CFAbsoluteTimeGetCurrent() - _bootStartTime;
        BOOL forceScreenshot = getenv("WINIOS_ALWAYS_SCREENSHOT") != NULL;
        uint64_t frames = self.presentedFrames;
        if (forceScreenshot || (uptime <= 240.0 && frames != _lastScreenshotFrames)) {
            NSString *docs = [self documentsPath];
            NSString *tmpPng = [docs stringByAppendingPathComponent:@"latest_screen.png.tmp"];
            NSString *dstPng = [docs stringByAppendingPathComponent:@"latest_screen.png"];
            if (hv_winvm_save_png(tmpPng.fileSystemRepresentation) == 0 &&
                rename(tmpPng.fileSystemRepresentation, dstPng.fileSystemRepresentation) == 0) {
                _lastScreenshotFrames = frames;
            }
        }
    }
    [self notifyChanged];
}

- (void)writeDiagnosticsSnapshot {
    NSString *docs = [self documentsPath];
    NSString *statusFile = [docs stringByAppendingPathComponent:@"boot_status.txt"];
    BOOL running = _vmRunning;
    double uptime = running ? (CFAbsoluteTimeGetCurrent() - _bootStartTime) : 0.0;
    CGSize framebuffer = self.framebufferSize;
    uint32_t w = (uint32_t)framebuffer.width, h = (uint32_t)framebuffer.height;
    uint64_t frames = [self presentedFrames];
    double presentRate = running && uptime > _lastReportedUptime &&
                         frames >= _lastReportedFrames ?
                         (double)(frames - _lastReportedFrames) / (uptime - _lastReportedUptime) : 0;
    _lastReportedUptime = uptime;
    _lastReportedFrames = frames;

    int kbdReady = 0, tabReady = 0;
    uint64_t usbDelivered = 0;
    uint64_t jitUsedBytes = 0, jitCapBytes = 0, jitFullFlushes = 0, wfiTicks = 0;
    double wfiIdlePct = _lastWfiIdlePct;
    NSString *gpuSnapshot = @"";
    if (running) {
        HvVirtioGpuStats gpu;
        int sampled = hv_winvm_gpu_stats(&gpu);
        if (sampled > 0) {
            gpuSnapshot = [NSString stringWithFormat:
                @"gpu_device_status: 0x%02x\ngpu_control_requests: %llu\n"
                @"gpu_last_command: 0x%04x\ngpu_pending_fences: %u\n"
                @"gpu_control_errors: %llu\ngpu_last_failed_command: 0x%04x\ngpu_last_error: 0x%04x\n"
                @"gpu_scanout: %u\ngpu_scanout_ready: %d\ngpu_scanout_revision: %llu\n"
                @"gpu_guest_driver_ready: %@\n",
                gpu.device_status, (unsigned long long)gpu.control_requests, gpu.last_command, gpu.pending_fences,
                (unsigned long long)gpu.control_errors, gpu.last_failed_command, gpu.last_error,
                gpu.scanout, gpu.scanout_ready, (unsigned long long)gpu.scanout_revision,
                (gpu.device_status & 4) ? @"true" : @"false"];
        } else if (sampled < 0) {
            gpuSnapshot = @"gpu_stats: device busy\n";
        }
        hv_winvm_usb_stats(&kbdReady, &tabReady, &usbDelivered);
        hv_winvm_engine_stats(&jitUsedBytes, &jitCapBytes, &jitFullFlushes, &wfiTicks);
        uint64_t nowMach = mach_absolute_time();
        if (_lastMachTicks > 0 && nowMach > _lastMachTicks && wfiTicks >= _lastWfiTicks && _configuredCPUs > 0) {
            double pct = 100.0 * (double)(wfiTicks - _lastWfiTicks) /
                         ((double)(nowMach - _lastMachTicks) * (double)_configuredCPUs);
            if (pct < 0.0) pct = 0.0;
            if (pct > 100.0) pct = 100.0;
            wfiIdlePct = pct;
            _lastWfiIdlePct = pct;
        }
        _lastMachTicks = nowMach;
        _lastWfiTicks = wfiTicks;
    }

    os_unfair_lock_lock(&_metricsLock);
    CGSize pt = _screenSizePts;
    CGFloat scale = _screenScale;
    NSInteger hingeStatus = _hingeStatus;
    double hingeDeg = _hingeAngleDegrees;
    os_unfair_lock_unlock(&_metricsLock);

    NSString *txt = [NSString stringWithFormat:
        @"vm_running: %@\n"
        @"vm_status: %@\n"
        @"jit_live: %@\n"
        @"jit_status: %@\n"
        @"uptime_sec: %.1f\n"
        @"cpus: %d\n"
        @"ram_mb: %llu\n"
        @"avail_mem_mb: %llu\n"
        @"jit_used_mb: %.1f\n"
        @"jit_cap_mb: %.0f\n"
        @"jit_full_flushes: %llu\n"
        @"wfi_idle_pct: %.1f\n"
        @"fb_size: %ux%u\n"
        @"frames_presented: %llu\n"
        @"display_present_rate_hz: %.1f\n"
        @"game_disk_bytes: %llu\n"
        @"%@"
        @"usb_kbd_ready: %d\n"
        @"usb_tab_ready: %d\n"
        @"usb_delivered: %llu\n"
        @"share_up: %d\n"
        @"oauth_safari: %d\n"
        @"hinge_status: %ld\n"
        @"hinge_angle_deg: %.1f\n"
        @"screen_pts: %.0fx%.0f @%.0fx\n",
        running ? @"true" : @"false",
        self.bootStatus ?: @"",
        self.isJITLive ? @"true" : @"false",
        self.jitStatusText ?: @"",
        uptime,
        _configuredCPUs,
        _configuredRamMB,
        [self availableMemoryMB],
        (double)jitUsedBytes / (1024.0 * 1024.0),
        (double)jitCapBytes / (1024.0 * 1024.0),
        jitFullFlushes,
        wfiIdlePct,
        w, h,
        frames,
        presentRate,
        _gameDiskBytes,
        gpuSnapshot,
        kbdReady,
        tabReady,
        usbDelivered,
        running ? hv_winvm_share_up() : 0,
        hv_share_url_handler_enabled(),
        (long)hingeStatus,
        hingeDeg,
        pt.width, pt.height, scale];
    [txt writeToFile:statusFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)handleVMExitWithReason:(NSString *)reason {
    _vmRunning = NO;
    [self stopDiagTimer];
    [[UIApplication sharedApplication] setIdleTimerDisabled:NO];
    [self reportBootStatus:[NSString stringWithFormat:@"Stopped (%@)", reason]];
}

- (void)sendTabletNormalizedX:(double)x y:(double)y buttons:(uint8_t)buttons wheel:(int8_t)wheel {
    if (!_vmRunning) return;
    hv_winvm_tablet(x, y, buttons, wheel);
}

- (void)sendKeyHid:(uint8_t)usage down:(BOOL)down {
    if (!_vmRunning) return;
    hv_winvm_key_hid(usage, down ? 1 : 0);
}

- (void)tapKeyHid:(uint8_t)usage {
    if (!_vmRunning) return;
    hv_winvm_key_hid(usage, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        hv_winvm_key_hid(usage, 0);
    });
}

- (void)sendKeyComboWithModifiers:(NSArray<NSNumber *> *)modifiers key:(uint8_t)usage {
    if (!_vmRunning) return;
    for (NSNumber *m in modifiers) {
        hv_winvm_key_hid((uint8_t)m.unsignedCharValue, 1);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        if (usage != 0) hv_winvm_key_hid(usage, 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(38 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (usage != 0) hv_winvm_key_hid(usage, 0);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                for (NSNumber *m in [modifiers reverseObjectEnumerator]) {
                    hv_winvm_key_hid((uint8_t)m.unsignedCharValue, 0);
                }
            });
        });
    });
}

- (void)sendWindowsKey {
    [self tapKeyHid:0xe3]; /* Left GUI / Windows key */
}

- (void)sendEscape {
    [self tapKeyHid:0x29]; /* Escape */
}

- (void)sendAltTab {
    [self sendKeyComboWithModifiers:@[@(0xe2)] key:0x2b];
}

- (void)sendCtrlAltDel {
    if (!_vmRunning) return;
    hv_winvm_send_ctrl_alt_del();
}

- (void)pressPowerButton {
    if (!_vmRunning) return;
    hv_winvm_power_button();
}

- (void)flushDisks {
    if (!_vmRunning) return;
    hv_winvm_flush_disks();
}

- (void)stopVM {
    if (!_vmRunning) return;
    hv_winvm_stop();
}

- (BOOL)useSafariForGuestLinks {
    return hv_share_url_handler_enabled() != 0;
}

- (void)setUseSafariForGuestLinks:(BOOL)useSafariForGuestLinks {
    hv_share_set_url_handler_enabled(useSafariForGuestLinks ? 1 : 0);
    [[NSUserDefaults standardUserDefaults] setBool:useSafariForGuestLinks forKey:@"winios.safariOAuthV2"];
}

- (nullable NSString *)takeGuestOpenURL {
    char *raw = hv_share_take_open_url();
    if (!raw) return nil;
    NSString *s = [NSString stringWithUTF8String:raw];
    free(raw);
    return s;
}

- (BOOL)takeGuestOAuthDone {
    return hv_share_take_oauth_done() != 0;
}

@end
