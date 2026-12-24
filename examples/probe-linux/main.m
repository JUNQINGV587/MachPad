// Probe: AppKit window + CAMetalLayer on iPad via AppKit shim.
// Linux build: Metal shader is compiled at runtime (newLibraryWithSource:),
// no offline metal compiler required. Falls back to clear-only rendering if
// runtime shader compilation is unavailable.
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <MetalFX/MetalFX.h>
#import <os/log.h>

static NSString *const kProbeShader =
    @"#include <metal_stdlib>\n"
    @"using namespace metal;\n"
    @"struct VOut { float4 pos [[position]]; float3 col; };\n"
    @"vertex VOut vmain(uint vid [[vertex_id]]) {\n"
    @"    const float2 p[3] = { float2(0, 0.7), float2(-0.7, -0.6), float2(0.7, -0.6) };\n"
    @"    const float3 c[3] = { float3(1, 0, 0), float3(0, 1, 0), float3(0, 0, 1) };\n"
    @"    VOut o; o.pos = float4(p[vid], 0, 1); o.col = c[vid];\n"
    @"    return o;\n"
    @"}\n"
    @"fragment float4 fmain(VOut in [[stage_in]], constant float &hue [[buffer(0)]]) {\n"
    @"    float3 shifted = in.col.zxy * hue + in.col * (1 - hue);\n"
    @"    return float4(shifted, 1);\n"
    @"}\n";

@interface ProbeView : NSView
@property (nonatomic) id<MTLDevice> device;
@property (nonatomic) id<MTLCommandQueue> queue;
@property (nonatomic) id<MTLRenderPipelineState> pipeline;
@property (nonatomic) float hue;
@end

@implementation ProbeView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    _device = MTLCreateSystemDefaultDevice();
    _queue = [_device newCommandQueue];
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = _device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    self.wantsLayer = YES;
    self.layer = layer;
    NSLog(@"PROBE device %@ queue %@ layer %@", _device ? @"OK" : @"FAILED", _queue ? @"OK" : @"FAILED", layer ? @"OK" : @"FAILED");

    // MFXPROBE (card civ7-mfx-probe): report MetalFX frame-interpolation capability
    // of this GPU. These APIs need macOS/iOS 26+; the probe device runs iPadOS 27.
    // No @available guard: this cross toolchain's trimmed libSystem.tbd does not
    // export __isPlatformVersionAtLeast, so the guard's runtime check fails to
    // link; per the card we ignore the availability warnings instead.
    {
        int fiSupDev = [MTLFXFrameInterpolatorDescriptor supportsDevice:_device];
        int fiSupM4 = [MTLFXFrameInterpolatorDescriptor supportsMetal4FX:_device];
        int tsSupDev = [MTLFXTemporalScalerDescriptor supportsDevice:_device];
        int tsSupM4 = [MTLFXTemporalScalerDescriptor supportsMetal4FX:_device];
        int spSupDev = [MTLFXSpatialScalerDescriptor supportsDevice:_device];
        int spSupM4 = [MTLFXSpatialScalerDescriptor supportsMetal4FX:_device];
        int m4Fam = [_device supportsFamily:MTLGPUFamilyMetal4];
        // os_log instead of NSLog: iOS privacy redacts dynamic NSLog strings to
        // <private>, hiding the device name the card's acceptance requires.
        // %{public}@ keeps the exact MFXPROBE line format with a visible name.
        os_log(OS_LOG_DEFAULT, "MFXPROBE device=%{public}@ frameInterpSupportsDevice=%d frameInterpSupportsMetal4FX=%d temporalSupportsDevice=%d temporalSupportsMetal4FX=%d spatialSupportsDevice=%d spatialSupportsMetal4FX=%d metal4Family=%d",
               _device.name ?: @"(none)", fiSupDev, fiSupM4, tsSupDev, tsSupM4, spSupDev, spSupM4, m4Fam);
    }

    NSError *err = nil;
    MTLCompileOptions *opts = [MTLCompileOptions new];
    id<MTLLibrary> lib = [_device newLibraryWithSource:kProbeShader options:opts error:&err];
    NSLog(@"PROBE runtime shader %@ %@", lib ? @"OK" : @"FAILED", err ?: @"");
    if (lib) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [lib newFunctionWithName:@"vmain"];
        d.fragmentFunction = [lib newFunctionWithName:@"fmain"];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        NSError *perr = nil;
        _pipeline = [_device newRenderPipelineStateWithDescriptor:d error:&perr];
        NSLog(@"PROBE pipeline %@ %@", _pipeline ? @"OK" : @"FAILED", perr ?: @"");
    }
    return self;
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    _hue = fmodf(_hue + 0.25f, 1.0f);
    NSLog(@"PROBE mouseDown at %.0f,%.0f hue %.2f", p.x, p.y, _hue);
}

- (void)draw {
    CAMetalLayer *layer = (CAMetalLayer *)self.layer;
    if (!layer || !_queue) return;
    CGSize size = self.bounds.size;
    if (size.width <= 0 || size.height <= 0) return;
    CGFloat scale = self.window.backingScaleFactor;
    layer.drawableSize = CGSizeMake(size.width * scale, size.height * scale);
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable) return;
    float h = _hue;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = drawable.texture;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.5 + 0.5 * h, 0.3, 0.6 - 0.4 * h, 1);
    id<MTLCommandBuffer> cb = [_queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    if (_pipeline) {
        [enc setRenderPipelineState:_pipeline];
        [enc setFragmentBytes:&h length:sizeof(float) atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [enc endEncoding];
    [cb presentDrawable:drawable];
    [cb commit];
    _hue = fmodf(_hue + 0.01f, 1.0f);
}
@end

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic) NSWindow *window;
@property (nonatomic) ProbeView *view;
@end

@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    NSLog(@"PROBE applicationDidFinishLaunching");
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 800, 600)
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    _window.title = @"macOS probe on iPad (Linux build)";
    _view = [[ProbeView alloc] initWithFrame:NSMakeRect(0, 0, 800, 600)];
    _window.contentView = _view;
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [NSTimer scheduledTimerWithTimeInterval:1.0 / 60 repeats:YES block:^(NSTimer *t) { [self.view draw]; }];
    NSLog(@"PROBE window shown %@", _window ? @"OK" : @"FAILED");
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return YES; }
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSLog(@"PROBE main");
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        AppDelegate *delegate = [AppDelegate new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
