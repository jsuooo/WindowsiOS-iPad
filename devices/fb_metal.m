#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <TargetConditionals.h>

#include <os/lock.h>
#include <stdatomic.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "fb_display.h"
#include "virtio_gpu.h"

#if !TARGET_OS_IPHONE
#define FB_SHADERS(...) @#__VA_ARGS__
static NSString *const kFbShaderSource = @"#include <metal_stdlib>\n"
#include "fb_shaders.h"
;
#undef FB_SHADERS
#endif

typedef struct {
    BOOL gpu;
    uint64_t scanout, cursor, cursorImage, ramfbHash;
} HvPresentRevision;

@interface HvFbMetalPresenter : NSObject {
@public
    HvFbDisplay *fb;
    os_unfair_lock lock;
    CAMetalLayer *layer;
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> pipeline;
    id<MTLRenderPipelineState> cursorPipeline;
    id<MTLTexture> texture;
    id<MTLBuffer> scanoutUpload;
    NSUInteger scanoutRowBytes;
    uint64_t uploadedFrame, uploadedRevision, uploadedCursor;
    BOOL textureForScanout;
    id<MTLTexture> cursorTexture;
    NSMutableData *scanoutCopy;
    dispatch_semaphore_t frameSlot;
    dispatch_source_t timer;
    _Atomic(uint64_t) framesPresented;
    HvPresentRevision lastPresented;
    CGSize lastDrawableSize;
}
- (instancetype)initWithDisplay:(HvFbDisplay *)display;
- (void)setTargetLayer:(CAMetalLayer *)newLayer;
- (void)tick;
@end

@implementation HvFbMetalPresenter

- (instancetype)initWithDisplay:(HvFbDisplay *)display {
    if ((self = [super init])) {
        fb = display;
        lock = OS_UNFAIR_LOCK_INIT;
        frameSlot = dispatch_semaphore_create(1);
        device = MTLCreateSystemDefaultDevice();
        if (device) {
            queue = [device newCommandQueue];
            NSError *err = nil;
#if TARGET_OS_IPHONE
            id<MTLLibrary> lib = [device newDefaultLibrary];
#else
            id<MTLLibrary> lib = [device newLibraryWithSource:kFbShaderSource options:nil error:&err];
#endif
            if (lib) {
                MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
                pd.vertexFunction = [lib newFunctionWithName:@"fb_vs"];
                pd.fragmentFunction = [lib newFunctionWithName:@"fb_fs"];
                MTLRenderPipelineColorAttachmentDescriptor *color = pd.colorAttachments[0];
                color.pixelFormat = MTLPixelFormatBGRA8Unorm;
                pipeline = [device newRenderPipelineStateWithDescriptor:pd error:&err];
                if (!pipeline) NSLog(@"WindowsiOS Metal frame pipeline: %@", err);
                pd.fragmentFunction = [lib newFunctionWithName:@"fb_cursor_fs"];
                color.blendingEnabled = YES;
                color.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
                color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                cursorPipeline = [device newRenderPipelineStateWithDescriptor:pd error:&err];
                if (!cursorPipeline) NSLog(@"WindowsiOS Metal cursor pipeline: %@", err);
            } else {
                NSLog(@"WindowsiOS Metal shader library unavailable: %@", err);
            }
        }
    }
    return self;
}

- (void)setTargetLayer:(CAMetalLayer *)newLayer {
    os_unfair_lock_lock(&lock);
    if (layer == newLayer) {
        lastDrawableSize = CGSizeZero;
        os_unfair_lock_unlock(&lock);
        return;
    }
    layer = newLayer;
    lastPresented = (HvPresentRevision){0};
    lastDrawableSize = CGSizeZero;
    if (layer && pipeline) {
        dispatch_block_t cfg = ^{
            newLayer.device = self->device;
            newLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            newLayer.framebufferOnly = YES;
        };
        if ([NSThread isMainThread]) cfg();
        else dispatch_async(dispatch_get_main_queue(), cfg);

        if (!timer) {
            dispatch_queue_t q = dispatch_queue_create("windowsios.fbmetal", DISPATCH_QUEUE_SERIAL);
            timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
            dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 60, 2 * NSEC_PER_MSEC);
            __weak HvFbMetalPresenter *weakSelf = self;
            dispatch_source_set_event_handler(timer, ^{
                [weakSelf tick];
            });
            dispatch_resume(timer);
        }
    } else if (!layer && timer) {
        dispatch_source_cancel(timer);
        timer = nil;
    }
    os_unfair_lock_unlock(&lock);
}

static uint64_t quick_frame_hash(const uint8_t *px, uint32_t w, uint32_t h, uint32_t stride) {
    uint64_t hash = ((uint64_t)w << 32) ^ h ^ stride;
    uint32_t step_y = h > 128 ? h / 128 : 1;
    for (uint32_t y = 0; y < h; y += step_y) {
        const uint8_t *row = px + (size_t)y * stride;
        uint32_t step_x = w > 64 ? w / 64 : 1;
        for (uint32_t x = 0; x < w; x += step_x) {
            uint32_t pixel;
            memcpy(&pixel, row + x * 4, sizeof pixel);
            hash = (hash ^ pixel) * 0x9e3779b97f4a7c15ull;
        }
    }
    return hash ? hash : 1;
}

- (void)prepareUploadTextureWithWidth:(NSUInteger)width
                               height:(NSUInteger)height
                               format:(MTLPixelFormat)format
                           forScanout:(BOOL)forScanout {
    if (texture.width == width && texture.height == height &&
        texture.pixelFormat == format && textureForScanout == forScanout) return;

    texture = nil;
    scanoutUpload = nil;
    scanoutRowBytes = 0;
    scanoutCopy = nil;
    uploadedRevision = 0;
    textureForScanout = forScanout;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                  width:width
                                                                                 height:height
                                                                              mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    NSUInteger alignment =
        forScanout ? [device minimumLinearTextureAlignmentForPixelFormat:format] : 0;
    if (alignment) {
        NSUInteger row = ((width * 4 + alignment - 1) / alignment) * alignment;
        if (row <= device.maxBufferLength / height) {
            id<MTLBuffer> upload = [device newBufferWithLength:row * height
                                                      options:MTLResourceStorageModeShared |
                                                              MTLResourceCPUCacheModeWriteCombined];
            desc.cpuCacheMode = upload.cpuCacheMode;
            texture = [upload newTextureWithDescriptor:desc offset:0 bytesPerRow:row];
            if (texture) {
                scanoutUpload = upload;
                scanoutRowBytes = row;
                return;
            }
        }
    }
    desc.cpuCacheMode = MTLCPUCacheModeDefaultCache;
    texture = [device newTextureWithDescriptor:desc];
}

- (id<MTLTexture>)drawTextureWithSize:(CGSize)drawableSize
                             revision:(HvPresentRevision *)revision
                               cursor:(uint8_t *)cursorPixels
                             position:(int32_t *)position
                            hasCursor:(BOOL *)hasCursor {
    uint32_t w = 0, h = 0, stride = 0;
    MTLPixelFormat format = MTLPixelFormatBGRA8Unorm;
    const uint8_t *pixels = NULL;
    uint64_t frameIdentity = 0;
    int gpuFrame = 0;
    if (fb->gpu) {
        WinRamfb frame;
        if (!hv_dev_try_lock(fb->m)) return nil;
        gpuFrame = hv_virtio_gpu_frame_info(fb->gpu, &frame);
        id<MTLTexture> gpuTexture = nil;
        if (gpuFrame == 1) {
            revision->gpu = YES;
            hv_virtio_gpu_revisions(fb->gpu, &revision->scanout, &revision->cursor);
            BOOL sameScanout = lastPresented.gpu && revision->scanout == lastPresented.scanout;
            if (sameScanout && revision->cursor == lastPresented.cursor &&
                CGSizeEqualToSize(drawableSize, lastDrawableSize)) {
                hv_dev_unlock(fb->m);
                return nil;
            }
            revision->cursorImage = hv_virtio_gpu_cursor_image_revision(fb->gpu);
            BOOL copyCursor = !cursorTexture || revision->cursorImage != uploadedCursor;
            *hasCursor = hv_virtio_gpu_cursor(fb->gpu, copyCursor ? cursorPixels : NULL, 64 * 64 * 4, position);
            gpuTexture = (__bridge id<MTLTexture>)hv_virtio_gpu_metal_texture(fb->gpu, &frame);
            if (!gpuTexture && textureForScanout && uploadedRevision == revision->scanout &&
                uploadedFrame == frame.addr) gpuTexture = texture;
            if (!gpuTexture) {
                w = frame.width;
                h = frame.height;
                if (frame.fourcc == WIN_RAMFB_XBGR) format = MTLPixelFormatRGBA8Unorm;
                [self prepareUploadTextureWithWidth:w height:h format:format forScanout:YES];
                frameIdentity = frame.addr;
                if (scanoutUpload) {
                    /* frameSlot excludes GPU reads from the prior frame while
                     * the CPU writes the texture's shared backing buffer. */
                    if (hv_virtio_gpu_frame_update(fb->gpu, &frame, uploadedFrame, uploadedRevision,
                                                   scanoutUpload.contents, scanoutUpload.length, scanoutRowBytes)) {
                        uploadedFrame = frame.addr;
                        uploadedRevision = revision->scanout;
                        gpuTexture = texture;
                    }
                } else if (texture) {
                    stride = w * 4;
                    size_t size = (size_t)stride * h;
                    if (scanoutCopy.length != size) scanoutCopy = [NSMutableData dataWithLength:size];
                    if (hv_virtio_gpu_frame_blit(fb->gpu, &frame, scanoutCopy.mutableBytes,
                                                size, stride)) {
                        pixels = scanoutCopy.bytes;
                    }
                }
            }
        }
        hv_dev_unlock(fb->m);
        if (gpuTexture) return gpuTexture;
        if (gpuFrame != 0 && !pixels) return nil;
    }
    if (gpuFrame == 0) {
        if (hv_fb_display_get_frame(fb, &pixels, &w, &h, &stride) != 0) return nil;
        revision->ramfbHash = quick_frame_hash(pixels, w, h, stride);
        if (!lastPresented.gpu && revision->ramfbHash == lastPresented.ramfbHash &&
            CGSizeEqualToSize(drawableSize, lastDrawableSize)) return nil;
        [self prepareUploadTextureWithWidth:w height:h format:format forScanout:NO];
    }

    [texture replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:pixels bytesPerRow:stride];
    if (gpuFrame == 1 && texture) {
        uploadedFrame = frameIdentity;
        uploadedRevision = revision->scanout;
    }
    return texture;
}

- (BOOL)submitFrame {
    os_unfair_lock_lock(&lock);
    CAMetalLayer *curLayer = layer;
    CGSize dsize = curLayer ? curLayer.drawableSize : CGSizeZero;
    if (dsize.width < 4 || dsize.height < 4 || !queue) {
        os_unfair_lock_unlock(&lock);
        return NO;
    }
    HvPresentRevision revision = {0};
    uint8_t cursorPixels[64 * 64 * 4];
    int32_t position[4];
    BOOL hasCursor = NO;
    id<MTLTexture> frame = [self drawTextureWithSize:dsize revision:&revision cursor:cursorPixels
                                           position:position hasCursor:&hasCursor];
    os_unfair_lock_unlock(&lock);
    if (!frame) return NO;

    id<CAMetalDrawable> drawable = [curLayer nextDrawable];
    if (!drawable) return NO;
    os_unfair_lock_lock(&lock);
    if (curLayer != layer) {
        os_unfair_lock_unlock(&lock);
        return NO;
    }

    float dstAspect = (float)drawable.texture.width / (float)drawable.texture.height;
    float srcAspect = (float)frame.width / (float)frame.height;
    float transform[4] = {fminf(1, srcAspect / dstAspect), fminf(1, dstAspect / srcAspect), 0, 0};

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = drawable.texture;
    rp.colorAttachments[0].loadAction = transform[0] == 1.f && transform[1] == 1.f ?
                                       MTLLoadActionDontCare : MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    if (!enc) {
        os_unfair_lock_unlock(&lock);
        return NO;
    }
    [enc setRenderPipelineState:pipeline];
    [enc setVertexBytes:transform length:sizeof(transform) atIndex:0];
    [enc setFragmentTexture:frame atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];

    if (hasCursor && cursorPipeline && !cursorTexture) {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:64 height:64 mipmapped:NO];
        desc.storageMode = MTLStorageModeShared;
        desc.usage = MTLTextureUsageShaderRead;
        cursorTexture = [device newTextureWithDescriptor:desc];
    }
    if (hasCursor && cursorPipeline && cursorTexture) {
        if (uploadedCursor != revision.cursorImage) {
            [cursorTexture replaceRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0
                               withBytes:cursorPixels bytesPerRow:64 * 4];
            uploadedCursor = revision.cursorImage;
        }
        float x = (float)position[0] - (float)position[2] + 32;
        float y = (float)position[1] - (float)position[3] + 32;
        float cursorTransform[4] = {
            transform[0] * 64 / frame.width, transform[1] * 64 / frame.height,
            transform[0] * (2 * x / frame.width - 1),
            transform[1] * (1 - 2 * y / frame.height),
        };
        NSUInteger left = (NSUInteger)((1 - transform[0]) * drawable.texture.width / 2);
        NSUInteger top = (NSUInteger)((1 - transform[1]) * drawable.texture.height / 2);
        [enc setScissorRect:(MTLScissorRect){left, top, drawable.texture.width - left * 2,
                                                     drawable.texture.height - top * 2}];
        [enc setRenderPipelineState:cursorPipeline];
        [enc setVertexBytes:cursorTransform length:sizeof(cursorTransform) atIndex:0];
        [enc setFragmentTexture:cursorTexture atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    }

    [enc endEncoding];
    [cb presentDrawable:drawable];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
        if (finished.status == MTLCommandBufferStatusCompleted) {
            atomic_fetch_add_explicit(&self->framesPresented, 1, memory_order_relaxed);
        } else {
            // The guest can leave the same boot frame on screen while loading.
            // Invalidate the cached presentation so the next tick retries it.
            os_unfair_lock_lock(&self->lock);
            self->lastDrawableSize = CGSizeZero;
            os_unfair_lock_unlock(&self->lock);
        }
        dispatch_semaphore_signal(self->frameSlot);
    }];
    [cb commit];
    lastPresented = revision;
    lastDrawableSize = dsize;
    os_unfair_lock_unlock(&lock);
    return YES;
}

- (void)tick {
    @autoreleasepool {
        if (dispatch_semaphore_wait(frameSlot, DISPATCH_TIME_NOW) != 0) return;
        if (![self submitFrame]) dispatch_semaphore_signal(frameSlot);
    }
}

@end

static HvFbMetalPresenter *ensure_presenter(HvFbDisplay *fb) {
    if (!fb) return nil;
    pthread_mutex_lock(&fb->mu);
    HvFbMetalPresenter *p = (__bridge HvFbMetalPresenter *)fb->metal;
    if (!p) {
        p = [[HvFbMetalPresenter alloc] initWithDisplay:fb];
        fb->metal = (__bridge_retained void *)p;
    }
    pthread_mutex_unlock(&fb->mu);
    return p;
}

void hv_fb_metal_set_layer(HvFbDisplay *fb, void *ca_metal_layer) {
    if (!fb || (!ca_metal_layer && !fb->metal)) return;
    HvFbMetalPresenter *p = ensure_presenter(fb);
    if (!p) return;
    [p setTargetLayer:(__bridge CAMetalLayer *)ca_metal_layer];
}

void hv_fb_metal_stop(HvFbDisplay *fb) {
    if (!fb) return;
    pthread_mutex_lock(&fb->mu);
    HvFbMetalPresenter *p = (__bridge_transfer HvFbMetalPresenter *)fb->metal;
    fb->metal = NULL;
    pthread_mutex_unlock(&fb->mu);
    [p setTargetLayer:nil];
}

uint64_t hv_fb_metal_frames(HvFbDisplay *fb) {
    if (!fb || !fb->metal) return 0;
    HvFbMetalPresenter *p = (__bridge HvFbMetalPresenter *)fb->metal;
    return atomic_load_explicit(&p->framesPresented, memory_order_relaxed);
}

static void release_screenshot(void *info, const void *data, size_t size) {
    (void)info;
    (void)size;
    free((void *)data);
}

void *hv_fb_copy_image(HvFbDisplay *fb) {
    if (!fb) return NULL;
    const uint8_t *px = NULL;
    uint32_t w = 0, h = 0, stride = 0;
    @autoreleasepool {
        uint8_t *copy = NULL;
        int gpuFrame = 0;
        BOOL rgb = NO;
        if (fb->gpu) {
            WinRamfb scanout;
            if (!hv_dev_try_lock(fb->m)) return NULL;
            gpuFrame = hv_virtio_gpu_frame_info(fb->gpu, &scanout);
            if (gpuFrame == 1) {
                w = scanout.width;
                h = scanout.height;
                size_t rowBytes = (size_t)w * 4;
                copy = malloc(rowBytes * h);
                rgb = scanout.fourcc == WIN_RAMFB_XBGR;
                // A renderer-owned texture may be private to the GPU. Diagnostics
                // can capture CPU-backed scanouts without a synchronous Metal readback.
                if (copy && !hv_virtio_gpu_frame_blit(fb->gpu, &scanout, copy, rowBytes * h, rowBytes)) {
                    free(copy);
                    copy = NULL;
                }
            }
            hv_dev_unlock(fb->m);
        }
        if (gpuFrame == 0) {
            if (hv_fb_display_get_frame(fb, &px, &w, &h, &stride) != 0) return NULL;
            size_t rowBytes = (size_t)w * 4;
            copy = malloc(rowBytes * h);
            if (copy) {
                for (uint32_t y = 0; y < h; y++) {
                    memcpy(copy + y * rowBytes, px + (size_t)y * stride, rowBytes);
                }
            }
        }
        if (!copy) return NULL;
        size_t rowBytes = (size_t)w * 4;
        size_t total = rowBytes * h;
        for (size_t offset = 0; rgb && offset < total; offset += 4) {
            uint8_t red = copy[offset];
            copy[offset] = copy[offset + 2];
            copy[offset + 2] = red;
        }

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, copy, total, release_screenshot);
        if (!prov || !cs) {
            if (prov) CGDataProviderRelease(prov);
            else free(copy);
            if (cs) CGColorSpaceRelease(cs);
            return NULL;
        }
        CGBitmapInfo bmi = kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst;
        CGImageRef img = CGImageCreate(w, h, 8, 32, rowBytes, cs, bmi, prov, NULL, false, kCGRenderingIntentDefault);
        CGDataProviderRelease(prov);
        CGColorSpaceRelease(cs);
        return img;
    }
}

int hv_fb_write_png(void *image, const char *path) {
    CGImageRef img = image;
    if (!img) return -1;
    @autoreleasepool {
        NSString *name = path ? [NSString stringWithUTF8String:path] : nil;
        NSURL *url = name ? [NSURL fileURLWithPath:name] : nil;
        int result = -1;
        if (url) {
            CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
            if (dst) {
                CGImageDestinationAddImage(dst, img, NULL);
                result = CGImageDestinationFinalize(dst) ? 0 : -1;
                CFRelease(dst);
            }
        }
        CGImageRelease(img);
        return result;
    }
}
