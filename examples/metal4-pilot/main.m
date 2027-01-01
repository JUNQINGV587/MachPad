// MachPad native pilot: Metal 4 compilation stage.
//
// Native UIKit app (no shims). Exercises the Metal 4 command model's compilation API:
//   * MTL4Compiler + MTL4LibraryDescriptor (runtime MSL compile, no offline metal compiler)
//   * asynchronous compilation tasks (MTL4CompilerTask completion handlers), off the render thread
//   * unspecialized (flexible) render pipeline state, specialized at runtime
//   * logical-to-physical color-attachment mapping via the inherited pipeline state
//     (demonstrated on an offscreen render pass and verified by readback)
//   * pipeline data set serializer: archive flushed to Documents and looked up on the next
//     launch, pipeline script serialized for offline (AOT) metal-tt generation
//   * compile time measured per launch and logged
//   * classic Metal 3 pipeline created and rendered offscreen as a regression check
//
// Log lines carry the prefix METAL4PILOT; read them with:
//   pymobiledevice3 developer dvt launch --stream <bundle-id>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>

#define PILOT_LOG(fmt, ...) NSLog((@"METAL4PILOT " fmt), ##__VA_ARGS__)

static NSString *const kM4Shader =
    @"#include <metal_stdlib>\n"
    @"using namespace metal;\n"
    @"struct VOut { float4 pos [[position]]; float4 col; };\n"
    @"vertex VOut vmain(uint vid [[vertex_id]]) {\n"
    @"    const float2 p[3] = { float2(0.0, 0.85), float2(-0.85, -0.75), float2(0.85, -0.75) };\n"
    @"    const float4 c[3] = { float4(1.0, 0.25, 0.25, 1.0), float4(0.25, 1.0, 0.35, 1.0), float4(0.25, 0.4, 1.0, 1.0) };\n"
    @"    VOut o; o.pos = float4(p[vid], 0.0, 1.0); o.col = c[vid]; return o;\n"
    @"}\n"
    @"fragment float4 fmain(VOut in [[stage_in]]) { return float4(in.col.rgb, 0.75); }\n";

static NSString *const kM3Shader =
    @"#include <metal_stdlib>\n"
    @"using namespace metal;\n"
    @"struct VOut { float4 pos [[position]]; float4 col; };\n"
    @"vertex VOut vmain(uint vid [[vertex_id]]) {\n"
    @"    const float2 p[3] = { float2(0.0, 0.8), float2(-0.8, -0.7), float2(0.8, -0.7) };\n"
    @"    VOut o; o.pos = float4(p[vid], 0.0, 1.0); o.col = float4(0.9, 0.8, 0.2, 1.0); return o;\n"
    @"}\n"
    @"fragment float4 fmain(VOut in [[stage_in]]) { return in.col; }\n";

static NSString *errText(NSError *e) {
    if (!e) return @"(nil)";
    return [NSString stringWithFormat:@"%@ (%@/%ld) %@ %@", e.localizedDescription, e.domain, (long)e.code,
            e.localizedFailureReason ?: @"",
            (e.userInfo[NSLocalizedRecoverySuggestionErrorKey] ?: @"")];
}

// Classic Metal 3 path: library and pipeline through the pre-Metal-4 API, offscreen triangle
// rendered, read back, pass/fail from the pixels found.
static void runMetal3Regression(id<MTLDevice> device) {
    NSError *err = nil;
    id<MTLLibrary> lib3 = [device newLibraryWithSource:kM3Shader options:[MTLCompileOptions new] error:&err];
    PILOT_LOG("metal3_library %s err=%s", lib3 ? "OK" : "FAILED", errText(err).UTF8String);
    if (!lib3) return;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.label = @"pilot-metal3";
    pd.vertexFunction = [lib3 newFunctionWithName:@"vmain"];
    pd.fragmentFunction = [lib3 newFunctionWithName:@"fmain"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    err = nil;
    id<MTLRenderPipelineState> ps = [device newRenderPipelineStateWithDescriptor:pd error:&err];
    PILOT_LOG("metal3_pipeline %s err=%s", ps ? "OK" : "FAILED", errText(err).UTF8String);
    if (!ps) return;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [device newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = tex;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.05, 0.05, 1.0);
    id<MTLCommandQueue> q = [device newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:ps];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    id<MTLBuffer> buf = [device newBufferWithLength:64 * 64 * 4 options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(64, 64, 1) toBuffer:buf destinationOffset:0
        destinationBytesPerRow:64 * 4 destinationBytesPerImage:64 * 64 * 4];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    const uint8_t *p = (const uint8_t *)buf.contents;
    int bright = 0;
    uint32_t checksum = 0;
    for (int i = 0; i < 64 * 64; i++) {
        uint8_t b = p[i * 4], g = p[i * 4 + 1], r = p[i * 4 + 2];
        checksum += (uint32_t)r + g + b;
        if (r > 60 || g > 60 || b > 60) bright++;
    }
    PILOT_LOG("metal3_render pixels=%d bright=%d checksum=%u %s", 64 * 64, bright, checksum, bright > 50 ? "PASS" : "FAIL");
}

// Read a 64x64 BGRA8Unorm shared texture back and count non-black pixels.
static int brightPixels(id<MTLDevice> device, id<MTLTexture> tex) {
    id<MTLCommandQueue> q = [device newCommandQueue];
    id<MTLBuffer> buf = [device newBufferWithLength:64 * 64 * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(64, 64, 1) toBuffer:buf destinationOffset:0
        destinationBytesPerRow:64 * 4 destinationBytesPerImage:64 * 64 * 4];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    const uint8_t *p = (const uint8_t *)buf.contents;
    int bright = 0;
    for (int i = 0; i < 64 * 64; i++) {
        uint8_t b = p[i * 4], g = p[i * 4 + 1], r = p[i * 4 + 2];
        if (r > 20 || g > 20 || b > 20) bright++;
    }
    return bright;
}

@interface PilotView : UIView
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) CAMetalLayer *metalLayer;
@property (nonatomic, strong) id<MTLRenderPipelineState> m4Pipeline;
@property (nonatomic, strong) id<MTLRenderPipelineState> m4MappingPipeline;
@property (nonatomic, strong) id<MTL4CommandQueue> m4Queue;
@property (nonatomic, strong) id<MTL4PipelineDataSetSerializer> m4Serializer;
@property (nonatomic) BOOL haveArchive;
@property (nonatomic) BOOL m4PipelineWasSpecialized;
@property (nonatomic) BOOL started;
@end

@implementation PilotView
+ (Class)layerClass { return [CAMetalLayer class]; }

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _device = MTLCreateSystemDefaultDevice();
        _metalLayer = (CAMetalLayer *)self.layer;
        _metalLayer.device = _device;
        _metalLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        _metalLayer.framebufferOnly = YES;
        _metalLayer.opaque = YES;
        _metalLayer.maximumDrawableCount = 3;
        self.opaque = YES;
        self.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.16 alpha:1.0];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat scale = self.window.screen.scale > 0 ? self.window.screen.scale : 2.0;
    CGSize s = CGSizeMake(self.bounds.size.width * scale, self.bounds.size.height * scale);
    if (s.width > 0 && s.height > 0) self.metalLayer.drawableSize = s;
}

- (void)runPilot {
    if (self.started) return;
    self.started = YES;
    id<MTLDevice> device = self.device;
    if (!device) { PILOT_LOG("FAIL no_device"); return; }
    PILOT_LOG("layer class=%s bounds=%@ drawableSize=%@", NSStringFromClass([self.layer class]).UTF8String,
              NSStringFromCGRect(self.layer.bounds), NSStringFromCGSize(self.metalLayer.drawableSize));
    PILOT_LOG("device name=%s metal4Family=%d metal3Family=%d",
              device.name.UTF8String, [device supportsFamily:MTLGPUFamilyMetal4] ? 1 : 0,
              [device supportsFamily:MTLGPUFamilyMetal3] ? 1 : 0);
    if (![device supportsFamily:MTLGPUFamilyMetal4]) { PILOT_LOG("FAIL metal4_not_supported"); return; }

    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *archivePath = [docs stringByAppendingPathComponent:@"metal4-pipeline-archive.bin"];
    NSString *archivePath2 = [docs stringByAppendingPathComponent:@"metal4-pipeline-archive.mtlb"];
    NSString *scriptPath = [docs stringByAppendingPathComponent:@"metal4-pipelines-script.txt"];
    BOOL haveArchive = [[NSFileManager defaultManager] fileExistsAtPath:archivePath];
    self.haveArchive = haveArchive;
    PILOT_LOG("launch archiveFile=%s", haveArchive ? "exists" : "absent");

    __weak PilotView *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __block id<MTLLibrary> lib = nil;
        __block id<MTLRenderPipelineState> basePS = nil;
        __block id<MTLRenderPipelineState> specPS = nil;
        __block id<MTLRenderPipelineState> mapPS = nil;
        __block id<MTL4Archive> archive = nil;
        NSError *err = nil;

        if (haveArchive) {
            archive = [device newArchiveWithURL:[NSURL fileURLWithPath:archivePath] error:&err];
            PILOT_LOG("cache_load %s err=%s", archive ? "OK" : "FAILED", errText(err).UTF8String);
            err = nil;
        }

        MTL4CompilerDescriptor *cd = [MTL4CompilerDescriptor new];
        cd.label = @"machpad-metal4-pilot";
        id<MTL4PipelineDataSetSerializer> serializer = nil;
        if (!haveArchive) {
            MTL4PipelineDataSetSerializerDescriptor *sd = [MTL4PipelineDataSetSerializerDescriptor new];
            sd.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureDescriptors |
                               MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
            serializer = [device newPipelineDataSetSerializerWithDescriptor:sd];
            cd.pipelineDataSetSerializer = serializer;
            PILOT_LOG("serializer %s", serializer ? "OK" : "FAILED");
        }
        id<MTL4Compiler> compiler = [device newCompilerWithDescriptor:cd error:&err];
        PILOT_LOG("compiler %s err=%s", compiler ? "OK" : "FAILED", errText(err).UTF8String);
        if (!compiler) return;

        // 1. Library: asynchronous compile task; completion handler runs off the render thread.
        MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
        ld.source = kM4Shader;
        ld.name = @"pilot-shaders";
        dispatch_semaphore_t semLib = dispatch_semaphore_create(0);
        CFAbsoluteTime tLib0 = CFAbsoluteTimeGetCurrent();
        __block NSError *libErr = nil;
        id<MTL4CompilerTask> libTask = [compiler newLibraryWithDescriptor:ld completionHandler:^(id<MTLLibrary> library, NSError *error) {
            lib = library; libErr = error; dispatch_semaphore_signal(semLib);
        }];
        PILOT_LOG("async_library_task %s", libTask ? "OK" : "NULL");
        dispatch_semaphore_wait(semLib, DISPATCH_TIME_FOREVER);
        CFAbsoluteTime tLib1 = CFAbsoluteTimeGetCurrent();
        PILOT_LOG("compile_library ms=%.2f %s err=%s", (tLib1 - tLib0) * 1000.0, lib ? "OK" : "FAILED", errText(libErr).UTF8String);
        if (!lib) return;

        MTL4LibraryFunctionDescriptor *vf = [MTL4LibraryFunctionDescriptor new];
        vf.name = @"vmain";
        vf.library = lib;
        MTL4LibraryFunctionDescriptor *ff = [MTL4LibraryFunctionDescriptor new];
        ff.name = @"fmain";
        ff.library = lib;

        // 2. Flexible (unspecialized) pipeline state for the drawable: blending left unspecialized.
        MTL4RenderPipelineDescriptor *pd = [MTL4RenderPipelineDescriptor new];
        pd.label = @"pilot-render-base";
        pd.vertexFunctionDescriptor = vf;
        pd.fragmentFunctionDescriptor = ff;
        pd.rasterSampleCount = 1;
        pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        pd.colorAttachments[0].blendingState = MTL4BlendStateUnspecialized;
        pd.colorAttachmentMappingState = MTL4LogicalToPhysicalColorAttachmentMappingStateIdentity;

        MTL4CompilerTaskOptions *to = nil;
        if (archive) {
            to = [MTL4CompilerTaskOptions new];
            to.lookupArchives = @[archive];
        }
        dispatch_semaphore_t semPS = dispatch_semaphore_create(0);
        CFAbsoluteTime tPS0 = CFAbsoluteTimeGetCurrent();
        __block NSError *psErr = nil;
        [compiler newRenderPipelineStateWithDescriptor:pd compilerTaskOptions:to completionHandler:^(id<MTLRenderPipelineState> state, NSError *error) {
            basePS = state; psErr = error; dispatch_semaphore_signal(semPS);
        }];
        dispatch_semaphore_wait(semPS, DISPATCH_TIME_FOREVER);
        CFAbsoluteTime tPS1 = CFAbsoluteTimeGetCurrent();
        PILOT_LOG("compile_pipeline ms=%.2f cache=%s %s err=%s", (tPS1 - tPS0) * 1000.0,
                  archive ? "with_archive" : "cold", basePS ? "OK" : "FAILED", errText(psErr).UTF8String);

        // 3. Runtime specialization of the flexible state (enables alpha blending).
        if (basePS) {
            MTL4RenderPipelineDescriptor *sp = [MTL4RenderPipelineDescriptor new];
            sp.label = @"pilot-render-specialized";
            sp.vertexFunctionDescriptor = vf;
            sp.fragmentFunctionDescriptor = ff;
            sp.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            sp.colorAttachments[0].blendingState = MTL4BlendStateEnabled;
            sp.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            sp.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            sp.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
            sp.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
            sp.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorZero;
            sp.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
            sp.colorAttachmentMappingState = MTL4LogicalToPhysicalColorAttachmentMappingStateIdentity;
            err = nil;
            specPS = [compiler newRenderPipelineStateBySpecializationWithDescriptor:sp pipeline:basePS error:&err];
            PILOT_LOG("specialize_pipeline %s err=%s", specPS ? "OK" : "FAILED", errText(err).UTF8String);
        }

        // 4. Inherited-mapping pipeline for the offscreen color-attachment mapping demo.
        MTL4RenderPipelineDescriptor *mp = [MTL4RenderPipelineDescriptor new];
        mp.label = @"pilot-render-mapped";
        mp.vertexFunctionDescriptor = vf;
        mp.fragmentFunctionDescriptor = ff;
        mp.rasterSampleCount = 1;
        mp.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
        mp.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        mp.colorAttachments[0].blendingState = MTL4BlendStateDisabled;
        mp.colorAttachmentMappingState = MTL4LogicalToPhysicalColorAttachmentMappingStateInherited;
        err = nil;
        mapPS = [compiler newRenderPipelineStateWithDescriptor:mp compilerTaskOptions:to error:&err];
        PILOT_LOG("compile_mapping_pipeline %s err=%s", mapPS ? "OK" : "FAILED", errText(err).UTF8String);

        // 5. Serialize the pipeline data set: archive for the next launch, script for AOT generation.
        if (serializer) {
            err = nil;
            BOOL ok1 = [serializer serializeAsArchiveAndFlushToURL:[NSURL fileURLWithPath:archivePath] error:&err];
            PILOT_LOG("serialize_archive bin %s err=%s", ok1 ? "OK" : "FAILED", errText(err).UTF8String);
            err = nil;
            BOOL ok2 = [serializer serializeAsArchiveAndFlushToURL:[NSURL fileURLWithPath:archivePath2] error:&err];
            PILOT_LOG("serialize_archive mtlb %s err=%s", ok2 ? "OK" : "FAILED", errText(err).UTF8String);
            err = nil;
            NSData *script = [serializer serializeAsPipelinesScriptWithError:&err];
            if (script) {
                BOOL wrote = [script writeToFile:scriptPath atomically:YES];
                PILOT_LOG("serialize_script OK bytes=%lu wrote=%d", (unsigned long)script.length, wrote ? 1 : 0);
            } else {
                PILOT_LOG("serialize_script FAILED err=%s", errText(err).UTF8String);
            }
        } else if (haveArchive) {
            PILOT_LOG("serialize_skipped archive_loaded");
        }

        // 6. Metal 3 regression offscreen render.
        runMetal3Regression(device);
        PILOT_LOG("compile_thread isMain=%d", [NSThread isMainThread] ? 1 : 0);

        PilotView *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.m4Pipeline = specPS ?: basePS;
        strongSelf.m4MappingPipeline = mapPS;
        strongSelf.m4Serializer = serializer;
        strongSelf.m4PipelineWasSpecialized = (specPS != nil);
        dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf startRendering];
        });
    });
}

- (void)startRendering {
    id<MTLDevice> device = self.device;
    if (!self.m4Pipeline) { PILOT_LOG("FAIL no_m4_pipeline"); return; }
    self.m4Queue = [device newMTL4CommandQueue];
    PILOT_LOG("m4_queue %s", self.m4Queue ? "OK" : "FAILED");
    if (!self.m4Queue) return;
    id<MTLResidencySet> layerSet = self.metalLayer.residencySet;
    PILOT_LOG("layer_residency_set %s", layerSet ? "OK" : "NULL");
    if (layerSet) [self.m4Queue addResidencySet:layerSet];
    PILOT_LOG("render_pipeline source=%s", self.m4PipelineWasSpecialized ? "specialized" : "base");
    [self runOffscreenMappingDemo];
    [self renderMetal4Frames];
}

// Offscreen color-attachment mapping demo: logical output 0 is mapped to physical attachment 1.
// Both physical attachments are cleared black; a triangle drawn through the Inherited-mapping
// pipeline must land in physical 1 only. Verified by readback.
- (void)runOffscreenMappingDemo {
    id<MTLDevice> device = self.device;
    if (!self.m4MappingPipeline || !self.m4Queue) { PILOT_LOG("mapping_demo SKIP pipeline=%d queue=%d", self.m4MappingPipeline ? 1 : 0, self.m4Queue ? 1 : 0); return; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex0 = [device newTextureWithDescriptor:td];
    id<MTLTexture> tex1 = [device newTextureWithDescriptor:td];
    MTLResidencySetDescriptor *rsd = [MTLResidencySetDescriptor new];
    rsd.label = @"pilot-mapping";
    rsd.initialCapacity = 4;
    NSError *rerr = nil;
    id<MTLResidencySet> rset = [device newResidencySetWithDescriptor:rsd error:&rerr];
    if (rset) {
        [rset addAllocation:tex0];
        [rset addAllocation:tex1];
        [rset commit];
        [self.m4Queue addResidencySet:rset];
    }
    id<MTL4CommandAllocator> alloc = [device newCommandAllocator];
    id<MTL4CommandBuffer> cb = [device newCommandBuffer];
    if (!alloc || !cb) { PILOT_LOG("mapping_demo SKIP alloc/cb"); return; }
    [cb beginCommandBufferWithAllocator:alloc];
    MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
    pass.supportColorAttachmentMapping = YES;
    pass.renderTargetWidth = 64;
    pass.renderTargetHeight = 64;
    for (int i = 0; i < 2; i++) {
        pass.colorAttachments[i].texture = (i == 0) ? tex0 : tex1;
        pass.colorAttachments[i].loadAction = MTLLoadActionClear;
        pass.colorAttachments[i].storeAction = MTLStoreActionStore;
        pass.colorAttachments[i].clearColor = MTLClearColorMake(0, 0, 0, 1);
    }
    id<MTL4RenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
    if (!enc) { PILOT_LOG("mapping_demo no_encoder"); [cb endCommandBuffer]; return; }
    MTLLogicalToPhysicalColorAttachmentMap *map = [MTLLogicalToPhysicalColorAttachmentMap new];
    [map setPhysicalIndex:1 forLogicalIndex:0];
    [enc setColorAttachmentMap:map];
    [enc setRenderPipelineState:self.m4MappingPipeline];
    MTLViewport vp = { 0.0, 0.0, 64.0, 64.0, 0.0, 1.0 };
    [enc setViewport:vp];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cb endCommandBuffer];
    MTL4CommitOptions *opt = [MTL4CommitOptions new];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSError *fbErr = nil;
    [opt addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        fbErr = feedback.error;
        dispatch_semaphore_signal(sem);
    }];
    id<MTL4CommandBuffer> bufs[1] = { cb };
    [self.m4Queue commit:bufs count:1 options:opt];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    PILOT_LOG("mapping_demo committed feedback_err=%s", errText(fbErr).UTF8String);
    int bright1 = brightPixels(device, tex1);
    int bright0 = brightPixels(device, tex0);
    PILOT_LOG("mapping_demo logical0->physical1 physical0_bright=%d physical1_bright=%d %s",
              bright0, bright1, (bright1 > 20 && bright0 == 0) ? "PASS" : "FAIL");
}

- (void)renderMetal4Frames {
    id<MTLDevice> device = self.device;
    if (!self.m4Pipeline || !self.m4Queue) { PILOT_LOG("FAIL no_render"); return; }
    id<MTLResidencySet> layerSet = self.metalLayer.residencySet;
    for (int frame = 0; frame < 3; frame++) {
        id<CAMetalDrawable> drawable = [self.metalLayer nextDrawable];
        if (!drawable) { PILOT_LOG("frame%d no_drawable", frame); continue; }
        id<MTL4CommandAllocator> alloc = [device newCommandAllocator];
        id<MTL4CommandBuffer> cb = [device newCommandBuffer];
        if (!alloc || !cb) { PILOT_LOG("frame%d no_cb alloc=%d cb=%d", frame, alloc ? 1 : 0, cb ? 1 : 0); continue; }
        [self.m4Queue waitForDrawable:drawable];
        [cb beginCommandBufferWithAllocator:alloc];
        if (layerSet) [cb useResidencySet:layerSet];
        MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
        pass.colorAttachments[0].texture = drawable.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.07, 0.09, 0.2, 1.0);
        pass.renderTargetWidth = drawable.texture.width;
        pass.renderTargetHeight = drawable.texture.height;
        CFAbsoluteTime te0 = CFAbsoluteTimeGetCurrent();
        id<MTL4RenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
        if (!enc) { PILOT_LOG("frame%d no_encoder", frame); [cb endCommandBuffer]; continue; }
        [enc setRenderPipelineState:self.m4Pipeline];
        MTLViewport vp = { 0.0, 0.0, (double)drawable.texture.width, (double)drawable.texture.height, 0.0, 1.0 };
        [enc setViewport:vp];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        [cb endCommandBuffer];
        id<MTL4CommandBuffer> bufs[1] = { cb };
        [self.m4Queue commit:bufs count:1];
        [self.m4Queue signalDrawable:drawable];
        [drawable present];
        CFAbsoluteTime te1 = CFAbsoluteTimeGetCurrent();
        PILOT_LOG("frame%d encoded_ms=%.2f size=%dx%d", frame, (te1 - te0) * 1000.0,
                  (int)drawable.texture.width, (int)drawable.texture.height);
    }
    PILOT_LOG("render_m4_done pipeline=%s", self.m4PipelineWasSpecialized ? "specialized" : "base");
}
@end

@interface PilotViewController : UIViewController
@property (nonatomic) BOOL started;
@end

@implementation PilotViewController
- (void)loadView {
    PilotView *v = [[PilotView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.view = v;
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.started) return;
    self.started = YES;
    [(PilotView *)self.view runPilot];
}
@end

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation SceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
    UIWindowScene *ws = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:ws];
    self.window.rootViewController = [[PilotViewController alloc] init];
    [self.window makeKeyAndVisible];
    PILOT_LOG("scene connected bounds=%s", NSStringFromCGRect(ws.coordinateSpace.bounds).UTF8String);
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    PILOT_LOG("did_finish_launching");
    return YES;
}
- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *cfg = [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:connectingSceneSession.role];
    cfg.delegateClass = [SceneDelegate class];
    return cfg;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}