# Feature study: MetalFX denoised upscaler, intersection function buffers, acceleration-structure build options, and neural rendering

Status: research note (read-only investigation; no code changes). App-agnostic by construction: every claim
stays true for any macOS app on Apple silicon. Sources are first-party (Apple documentation, the Metal Shading
Language specification, WWDC session pages) except where explicitly labeled third-party. Items that could not be
verified are marked **(not found)** or **(speculation)**.

Reviewed runtime context: the compatibility layer in this repository (runtime shim + converter) and the merged
observation probes in `shim/overrides/MetalFX.m` (P1/P2/P4) and `shim/overrides/Metal.m` (device capability
probes). Platform floors below refer to the public Apple symbol metadata; the repo's target iPad runtime carries
both the Metal 3 and Metal 4 MetalFX surfaces.

## 0. Summary table

| Feature | App-side required inputs / changes | Capability query | Compat layer observable / pass-through | Reachable without app source | Sources |
|---|---|---|---|---|---|
| (a) MetalFX temporal denoised upscaler | Renderer must produce low-res color + depth + motion vectors + per-frame jitter, and noise-free auxiliary buffers (normals, diffuse albedo, roughness, specular albedo; optional: specular hit distance, denoise strength mask, transparency overlay, reactive mask, exposure); output texture needs `ShaderWrite`. Source-level renderer integration. | `+[MTLFXTemporalDenoisedScalerDescriptor supportsDevice:]` (Metal 3 path); `+supportsMetal4FX:` plus an `MTL4Compiler` for the Metal 4 path (`newTemporalDenoisedScalerWithDevice:compiler:`). | Yes / yes. P4 probe logs the Metal 4 factory, `+supportsMetal4FX:`, and MTL4 FX `encodeToCommandBuffer:` (first 3 calls); P1 logs temporal-scaler inputs. Pass-through is native. Cannot synthesize the auxiliary buffers. | Passively yes **if the app already uses it** (runs natively, layer only observes). The layer cannot introduce it: the denoiser inputs are renderer state that does not exist unless the app renders them. The existing frame-interpolation path proves the layer can encode its own MetalFX objects when the app's own outputs exist as inputs. | S1 S2 S3 S4 S5 S13 S20 S22 S23 |
| (b) Intersection function buffers (IFB) | Source-level: shader intersector tagged `intersection_function_buffer` with `set_geometry_multiplier` / `set_base_id`; host-side per-instance and per-geometry `intersectionFunctionTableOffset`; an `MTLBuffer` holding intersection-function handles passed as `MTLIntersectionFunctionBufferArguments` to `intersect` (must be SIMD-group uniform). | None IFB-specific **(not found)**; gated by Metal 4 availability (`supportsFamily:MTLGPUFamilyMetal4`, OS 26). | Pass-through yes (native API on device). Observability limited to generic encoder / AS-build logging; no IFB-specific probe exists today. | No. Requires the app's shaders and acceleration-structure build code; a shim cannot inject intersection functions into a compiled metallib. | S11 S12 S15 S17 S22 |
| (c) Acceleration-structure build usage flags | Small source-level change: set `MTLAccelerationStructureUsage` per build (`refit`, `preferFastBuild`, `preferFastIntersection`, `minimizeMemory`, `extendedLimits`; the last two are new at 26.0). Metal 3: `MTLAccelerationStructureDescriptor.usage`. | None documented **(not found)**; flags are build-time options, no `supports*` query. | Pass-through yes. In principle the layer could intercept/override descriptor `usage` values at build time **(speculation, not implemented, not recommended without evidence)**. | Partially, in principle only: flipping flags changes build-time trade-offs of the app's own structures; no functional or visual gain without app awareness. Marked speculation. | S7 S8 S9 S17 |
| (d) Neural shading / neural rendering | Source-level: CoreML model converted to a Metal ML package run by `MTL4MachineLearningCommandEncoder` inside the command buffer, and/or MSL `TensorOps` networks inside shaders (M5 / A19 Pro GPU neural accelerators), and/or the MetalFX neural denoise+upscale of (a). | OS/family level only (26+, `MTLGPUFamilyMetal4`); no TensorOps/ML-encoder-specific query **(not found)**. | Pass-through yes. Observability is generic (new encoder type on `MTL4CommandBuffer`; hookable in principle, no probe today). | No. Requires app models/shaders/command-buffer integration. | S13 S14 S16 S18 S19 S20 S21 |

## 1. Feature (a): MetalFX temporal denoised upscaler

### 1.1 What it is

The denoised upscaler merges denoising and upscaling into one ML effect: the app renders a noisy low-resolution
frame (for ray-traced scenes often one or a few samples per pixel) plus noise-free auxiliary buffers, and the
scaler outputs a denoised high-resolution frame. Apple's framing (WWDC25 Session 211, chapter "Denoise while
upscaling", 19:25): "The new MetalFX API enhances real-time ray-tracing rendering pipelines by integrating
denoising directly into the upscaling process. This simplifies the traditional approach, which involves separate
tracing, denoising, and composition steps. By specifying noise-free auxiliary buffers such as normals, diffuse
albedo, roughness, and specular albedo, you can get robust, high-performance, and high-quality results without
the need for separate parameter tuning for each scene." (S17)

WWDC26 Session 359 calls it "a combined neural upscaler and denoiser, the platform-integrated solution,
optimized for Apple silicon" (S20). The 2026 Metal guide adds that the redesigned temporal upscaler "harnesses
both the Neural Engine and Neural Accelerators on M5 Pro and M5 Max" and can "reconstruct fine detail from
significantly lower render resolutions", with subrectangle handling for dynamic resolution, motion-vector
pass-through, and distortion fields for post-process effects (S21, qualitative only; no public numbers).

### 1.2 API surface and availability

Symbols (current Apple documentation metadata, fetched 2027-01-01):

- `MTLFXTemporalDenoisedScaler` (protocol, Metal 3 command-buffer path): iOS/iPadOS/Mac Catalyst 18.0+,
  macOS 26.0+, tvOS 27.2+ (S2).
- `MTLFXTemporalDenoisedScalerDescriptor`: same floors (S3).
- `MTLFXTemporalDenoisedScalerBase` (shared per-frame properties; inherits `MTLFXFrameInterpolatableScaler`):
  26.0+ across platforms, tvOS 27.2+ (S1).
- `MTL4FXTemporalDenoisedScaler` (Metal 4 path): 26.0+, visionOS unavailable; `encodeToCommandBuffer:` takes
  `id<MTL4CommandBuffer>` (S4, S23).

The asymmetry (iOS floor 18.0 vs macOS floor 26.0 for the Metal 3 variant) is what Apple's symbol metadata
currently states; the cause is not explained in reviewed sources **(unresolved)**. WWDC25 211 presents
denoise-upscaling as new in 2025, while the metadata backdates the iOS class to 18.0; both are reported as-is.

Creation and encoding, Metal 3 vs Metal 4:

- Metal 3: `[desc newTemporalDenoisedScalerWithDevice:]` -> `id<MTLFXTemporalDenoisedScaler>`;
  `encodeToCommandBuffer:` with `id<MTLCommandBuffer>`.
- Metal 4: `[desc newTemporalDenoisedScalerWithDevice:compiler:]` (needs an `MTL4Compiler`) ->
  `id<MTL4FXTemporalDenoisedScaler>`; `encodeToCommandBuffer:` with `id<MTL4CommandBuffer>` (S4, S23).
- The Xcode 26 beta SDK header diff (third-party mirror of Apple headers, S23) shows all four `MTL4FX*`
  protocol headers are new in Xcode 26, and that `MTLFXFrameInterpolatorDescriptor` gained `denoiserScaler` /
  `denoiserScaler4` properties - the denoised scaler can be handed to the frame interpolator.
- Note: the WWDC25 211 sample code calls `newTemporalDenoisedScalerWithDevice:` on
  `MTLFXTemporalScalerDescriptor`, while current documentation places the factory on
  `MTLFXTemporalDenoisedScalerDescriptor` (`makeTemporalDenoisedScaler(device:)` /
  `makeTemporalDenoisedScaler(device:compiler:)`, S3). The sample likely reflects an earlier SDK layout;
  **discrepancy flagged, not resolved**.

### 1.3 Required application inputs (cannot be synthesized by a compatibility layer)

Per-frame inputs on `MTLFXTemporalDenoisedScalerBase` (S1) and descriptor configuration (S3):

Required from the app renderer, at render resolution:

- `colorTexture` (+ `colorTextureFormat` / `colorTextureUsage`)
- `depthTexture` (+ format/usage; `isDepthReversed` for reversed-Z)
- `motionTexture` (+ format/usage) with `jitterOffsetX/Y` (pixel-space jitter) and
  `motionVectorScaleX/Y` (converts raw motion vectors to input-resolution pixel displacement)
- `outputTexture` (+ `outputTextureUsage`). The official integration guide (Apple's game-porting skill library,
  S22) notes the output texture must include `MTLTextureUsageShaderWrite` because MetalFX writes it via
  internal compute shaders; missing it causes silent black output.
- History/reset: `shouldResetHistory` (first frame, scene cuts, camera teleports).
- Dynamic resolution: `inputContentMinScale` / `inputContentMaxScale`; descriptor-side
  `supportedInputContentMin/MaxScale(device:)`.
- Camera: `viewToClipMatrix`, `worldToViewMatrix` (present on the denoised base protocol).

Denoiser auxiliary buffers (noise-free G-buffer-style; the app must render them):

- `normalTexture` - session guidance (S17): world-space, signed data format; the wrong convention degrades
  quality when the camera orientation changes.
- `diffuseAlbedoTexture` - "the strongest signal for denoising" (S20); keep it noise-free and close to the
  desired final result; metallic materials should be darker.
- `roughnessTexture`, `specularAlbedoTexture` (specular albedo should carry the Fresnel term; metals carry color).
- Optional, each behind a descriptor enable flag (S3): `specularHitDistanceTexture`
  (`isSpecularHitDistanceTextureEnabled`), `denoiseStrengthMaskTexture` (`isDenoiseStrengthMaskTextureEnabled`;
  0 = no denoising, 1 = max strength, e.g. sky - S20), `transparencyOverlayTexture`
  (`isTransparencyOverlayTextureEnabled`; particles/fog/volumetrics/sky that are already noise-free get
  upscaled and composited only - S20), `reactiveMaskTexture` (`isReactiveMaskTextureEnabled`).
- Exposure: `preExposure` property, `exposureTexture`, `isAutoExposureEnabled` (S1, S3). Session 211 also
  demonstrates an exposure debugger tool for verifying the exposure value passed to the upscaler
  (per session walkthrough; the environment-variable name is not in the written page text).

Descriptor also carries `requiresSynchronousInitialization` and per-input pixel formats (S3).

### 1.4 Capability queries

- `+[MTLFXTemporalDenoisedScalerDescriptor supportsDevice:]` - Metal 3 path (S3).
- `+[MTLFXTemporalDenoisedScalerDescriptor supportsMetal4FX:]` - "returns true if the device supports
  denoising scaling for Metal 4" (S5). The Metal 4 factory additionally needs an `MTL4Compiler`.
- General Metal 4 gating: `[device supportsFamily:MTLGPUFamilyMetal4]` (S22, translating-to-metal4-api skill).
- No per-auxiliary-input capability query is documented; enable flags in the descriptor are the app-side
  configuration, not device queries.

### 1.5 Compatibility-layer position

- The merged P4 probes (this repo, `shim/overrides/MetalFX.m`) already record: the four Metal 4 FX descriptor
  factories including `MTLFXTemporalDenoisedScalerDescriptor newTemporalDenoisedScalerWithDevice:compiler:`;
  `+supportsMetal4FX:` on descriptor classes; and `encodeToCommandBuffer:` on the returned MTL4 FX objects
  (first 3 calls each). P1 logs the app's temporal-scaler inputs; P2 counts the app's own
  `+supportsMetal4FX:` probing. `shim/overrides/Metal.m` logs `supportsFamily:` / `supportsFeatureSet:`
  answers (including any forced answers, labeled as overrides).
- Pass-through is native: when an app creates and encodes its own denoised scaler, it runs unmodified; the
  layer's role is observation only.
- Boundary: the layer cannot fabricate normals / albedo / roughness / specular buffers, motion vectors, jitter,
  or exposure - those are renderer state. If an app does not use the denoised scaler, the layer cannot
  meaningfully introduce one, because the inputs do not exist. The existing frame-interpolation path shows the
  layer *can* encode its own MetalFX objects, but only by feeding it the app's own scaler outputs; that trick
  does not generalize to denoising inputs the app never renders.
- If apps adopt the denoised scaler at scale, a future implementation card could extend P1-style input
  probing to the denoised inputs (a probe, not synthesis). No shim work is required today.

## 2. Feature (b): Intersection function buffers (Metal 4)

### 2.1 What it is

MSL spec (2026-06-04 edition, S12): "In Metal 4 and later, you can use indirect function buffers to associate
geometry in a scene with a set of shaders that operate on that geometry in the acceleration structure. The user
provides a buffer containing intersection_function_buffer_arguments." (spec section 6.19.8)

WWDC25 211 (chapter "Trace rays with Metal 4", 13:50): "Metal 4 adds a number of new ray tracing features
related to acceleration structure builds and intersection functions. If you're porting from other APIs, it's
easy to port your Shader Binding Tables to Metal intersection function buffers." (S17)

### 2.2 Required application inputs / changes (source-level)

Host side:

- Per-instance offset: `MTLAccelerationStructureInstanceDescriptor.intersectionFunctionTableOffset` - Metal 3
  era symbol (documentation metadata iOS 14 / macOS 11): "Metal adds this property to the value in the
  instance's [...] and looks up the entry at that index" in the intersection function table (S10).
- Per-geometry offset: `MTL4AccelerationStructureGeometryDescriptor.intersectionFunctionTableOffset` (26.0+)
  (S11).
- The buffer itself: `intersection_function_buffer_arguments` struct - `intersection_function_buffer` (device
  pointer to a buffer "containing intersection function handles", 4-byte aligned),
  `intersection_function_buffer_size`, `intersection_function_stride` (stride between entries; supported range
  in 8-byte increments) (S12 section 6.19.8, S11-docs). The host-side API that populates the buffer with
  function handles is not enumerated on the documentation pages reviewed **(not found)**; the WWDC25 211 sample
  uses an app-managed buffer (`raytracingResources.ifbBuffer`) passed through as arguments (S17).

Shader side (MSL):

- Intersector tagged `intersection_function_buffer`, e.g.
  `metal::raytracing::intersector<intersection_function_buffer, instancing, triangle>` (S17 sample).
- `set_geometry_multiplier(n)` - number of ray types per geometry; default 1. `set_base_id(i)` - ray-type base
  index; default 0. "the calculation of base index and geometry multiplier use the lower 4 bits" (S12
  section 6.19.4).
- `intersect(...)` takes the optional `ifba` argument of type `intersection_function_buffer_arguments` when the
  tags include `intersection_function_buffer`: "ifba.intersection_function_buffer must be uniform within the
  SIMD-group of the call" (S12 section 6.19.2). A `user_data` tag pairs with `ifba`.

Porting notes (WWDC25 211, S17; official skill library S22): D3D12 Shader Binding Tables map to Metal IFBs;
differences: Metal sets the buffer/stride/offset per intersector in-shader (SIMD-group uniform) while DX12 sets
them host-side at raytrace-dispatch descriptor creation; in Metal the application sets geometry-level offsets,
in DX12 they are generated.

### 2.3 Capability queries

No IFB-specific `supports*` query was found in the reviewed sources **(not found)**. Practical gating is
Metal 4 availability: `supportsFamily:MTLGPUFamilyMetal4` plus OS 26 (the MTL4 geometry descriptor and the
MSL feature are 26.0 features).

### 2.4 Compatibility-layer position

- Pass-through: native - nothing to shim for correct execution on device.
- Observability: AS builds flow through `MTL4ComputeCommandEncoder` (Metal 4 merged the acceleration-structure
  encoder into compute, S22); generic encoder-level logging could record build calls, but no IFB-specific
  probe exists today, and IFB contents (function handles) are opaque at the ObjC boundary.
- Source changes are unavoidable for apps: shaders are compiled into the app's metallib; a runtime shim
  cannot add intersection functions or re-tag intersectors.
- Reachable without app source: **no**.

## 3. Feature (c): Acceleration-structure build usage flags

### 3.1 The flags

`MTLAccelerationStructureUsage` (S7) cases with documentation-metadata availability:

| Case | Floors (per Apple symbol metadata) | Notes |
|---|---|---|
| `refit` | iOS 14 / macOS 11 | original |
| `preferFastBuild` | iOS 14 / macOS 11 | original |
| `extendedLimits` | iOS 15 / macOS 12 | larger-scene support |
| `preferFastIntersection` | 26.0 all platforms | **new in Metal 4** |
| `minimizeMemory` | 26.0 all platforms | **new in Metal 4** |

WWDC25 211 (S17) frames the Metal 4 additions as: bias toward fast intersection queries (reducing ray-trace
time) or minimize acceleration-structure memory; the flags can be set per build rather than globally. Qualitative
benefit only - no public performance numbers **(not found)**.

### 3.2 Where they are set

- Metal 3: `MTLAccelerationStructureDescriptor.usage` - "The options that describe how you intend to use the
  acceleration structure" (S8).
- Metal 4: the `MTL4AccelerationStructureDescriptor` family references the same `MTLAccelerationStructureUsage`
  type in its documentation group, but the MTL4 descriptor page does not enumerate a `usage` member of its own
  **(placement on the MTL4 descriptor not enumerated on that page; per-build semantics per WWDC25 211)**.

### 3.3 Capability queries and compat-layer position

- No `supports*` query documented for the flags **(not found)**; they are options, and behavior when a given
  device ignores a flag is not documented **(not found)**.
- Pass-through: native.
- In principle the compatibility layer could intercept descriptor `usage` values when it observes AS builds
  **(speculation; not implemented; not recommended without evidence of benefit)**.
- Reachable without app source: partially, in principle only - flag flipping changes build-time trade-offs of
  the app's own structures, with no functional or visual gain unless the app is aware; marked speculation.

## 4. Feature (d): Neural shading / neural rendering

### 4.1 Terminology

The reviewed Apple sources use "neural rendering pipelines" (WWDC26 359 title), "neural denoising / neural
upscaling" (MetalFX), "metal tensors" / TensorOps (WWDC26 330), and "neural accelerators" (M5 / A19 Pro GPU).
The exact phrase "neural shading" does not appear in the reviewed sources **(not found)**; this section covers
the capability cluster the term maps to.

### 4.2 The three integration levels (WWDC26 359, S20)

1. **MetalFX neural denoise + upscale** - "a ready-to-use neural denoising and upscaling API as a fully
   integrated, black box solution" (this is feature (a)).
2. **ML command encoder** - `MTL4MachineLearningCommandEncoder` (26.0+ all platforms, S13) runs CoreML models
   converted to Metal ML packages "directly in your command buffer" alongside render and compute work,
   "without needing to synchronize or wait for the CPU" (Apple docs "Machine learning passes", S14; WWDC25
   262 "Combine Metal 4 machine learning and graphics", S16). The 359 demo replaces a multi-stage
   post-processing chain with a single neural tone-mapper evaluation in the same command buffer and frame.
3. **TensorOps in shaders** - "The TensorOps API provides the building blocks to design and run custom models
   directly in your shaders, enabling you to fully leverage the neural accelerator introduced in our M5 and
   A19 Pro Apple silicon GPUs" (S20). TensorOps is an MSL API accelerating tensor operations (matrix multiply,
   convolution; WWDC26 330, S18). MSL spec lists "Tensors (section 2.22)" and "Metal Performance Primitives
   (section 7)" under "New in Metal 4" (S12 appendix 9.2). Version-floor detail from a third-party skills
   repo (labeled): TensorOps surface 26.x, bfloat element types 26.1, multiplane quantized tensors 27.0.

### 4.3 Production guidance from WWDC26 359 (S20)

- Keep auxiliary inputs noise-free; build debug views per input and inspect with GPU capture frame-by-frame.
- Diffuse albedo is the strongest denoising signal.
- Transparency overlay for already-noise-free effects (particles, fog, volumetrics, sky): upscaled and
  composited only.
- Denoise strength mask to skip denoising in selected regions (0..1).
- Reflections/transmission: mirrors have no color of their own - the session demonstrates replacing reflected/
  refracted geometry's albedo/normals/roughness, blended by Fresnel, into the auxiliary inputs.
- Motion vectors should be dejittered; unreliable-motion regions use the reactive mask.

### 4.4 Capability queries and compat-layer position

- No ML-encoder- or TensorOps-specific device query documented beyond OS/family availability **(not found)**.
- Pass-through: native. Observability: the ML encoder is a new encoder type on `MTL4CommandBuffer` -
  hookable in principle, no probe today. Source changes are unavoidable (models/shaders).
- Reachable without app source: **no**.

## 5. Compatibility-layer boundary statement (explicit)

What the layer **cannot** do for these features:

- Synthesize denoiser inputs (normals, diffuse/specular albedo, roughness, specular hit distance,
  denoise strength mask, transparency overlay, reactive mask, exposure) - these are renderer state.
- Inject intersection functions, re-tag intersectors, or rewrite the app's compiled shaders (IFB).
- Provide neural models or TensorOps networks the app has not authored.

What the layer **can** do:

- Pass through: all four features execute natively on device; the shim adds no correctness risk.
- Log / probe: P1 (temporal-scaler inputs, every 60 encodes), P2 (app-side `+supportsMetal4FX:` counting),
  P4 (Metal 4 FX factories incl. the denoised descriptor, `+supportsMetal4FX:`, MTL4 FX encode - first 3
  calls), and device-capability probes in `Metal.m` (incl. `supportsFamily:`). The merged P4 probe work covers
  the Metal 4 FX factory/encode observation side.
- Encode its own MetalFX objects only when the app's own outputs exist as inputs (proven by the
  frame-interpolation path, which reuses the app's scaler color/depth/motion outputs), switch-gated and
  degrading to no-op on failure.

Recommendation for this study's follow-up: keep observation-only behavior; if field logs show apps adopting
the denoised scaler, scope a new probe card (extend P1-style input logging to denoised inputs). Items (b),
(c), (d) need no shim work beyond optional generic logging.

## 6. Sources

First-party (Apple):

- S1  MTLFXTemporalDenoisedScalerBase: https://developer.apple.com/documentation/metalfx/mtlfxtemporaldenoisedscalerbase
- S2  MTLFXTemporalDenoisedScaler: https://developer.apple.com/documentation/metalfx/mtlfxtemporaldenoisedscaler
- S3  MTLFXTemporalDenoisedScalerDescriptor: https://developer.apple.com/documentation/metalfx/mtlfxtemporaldenoisedscalerdescriptor
- S4  MTL4FXTemporalDenoisedScaler: https://developer.apple.com/documentation/metalfx/mtl4fxtemporaldenoisedscaler
- S5  supportsMetal4FX(_:) on the denoised descriptor: https://developer.apple.com/documentation/metalfx/mtlfxtemporaldenoisedscalerdescriptor/supportsmetal4fx(_:)
- S6  MTLFXTemporalScalerDescriptor (newTemporalScalerWithDevice:compiler:): https://developer.apple.com/documentation/metalfx/mtlfxtemporalscalerdescriptor
- S7  MTLAccelerationStructureUsage: https://developer.apple.com/documentation/metal/mtlaccelerationstructureusage
- S8  MTLAccelerationStructureDescriptor.usage: https://developer.apple.com/documentation/metal/mtlaccelerationstructuredescriptor/usage
- S9  MTL4AccelerationStructureDescriptor: https://developer.apple.com/documentation/metal/mtl4accelerationstructuredescriptor
- S10 MTLAccelerationStructureInstanceDescriptor.intersectionFunctionTableOffset: https://developer.apple.com/documentation/metal/mtlaccelerationstructureinstancedescriptor/intersectionfunctiontableoffset
- S11 MTL4AccelerationStructureGeometryDescriptor.intersectionFunctionTableOffset: https://developer.apple.com/documentation/metal/mtl4accelerationstructuregeometrydescriptor/intersectionfunctiontableoffset
- S12 Metal Shading Language Specification (PDF, 2026-06-04, 383 pp.): https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf - sections 6.19.2 (ifba argument), 6.19.4 (set_base_id / set_geometry_multiplier), 6.19.8 (intersection function buffer descriptors), appendix 9.2 (new in Metal 4: IFB, Tensors, MPP)
- S13 MTL4MachineLearningCommandEncoder: https://developer.apple.com/documentation/metal/mtl4machinelearningcommandencoder
- S14 Machine learning passes: https://developer.apple.com/documentation/metal/machine-learning-passes
- S15 MTLIntersectionFunctionBufferArguments: https://developer.apple.com/documentation/metal/mtlintersectionfunctionbufferarguments
- S16 WWDC25 262 "Combine Metal 4 machine learning and graphics": https://developer.apple.com/videos/play/wwdc2025/262/
- S17 WWDC25 211 "Go further with Metal 4 games" (chapters 2:13 / 7:17 / 13:50 / 19:25 / 26:08; sample code): https://developer.apple.com/videos/play/wwdc2025/211/
- S18 WWDC26 330 "Optimize custom machine learning operations with Metal tensors": https://developer.apple.com/videos/play/wwdc2026/330/
- S19 WWDC25 205 "Discover Metal 4": https://developer.apple.com/videos/play/wwdc2025/205/
- S20 WWDC26 359 "Build real-time neural rendering pipelines with Metal": https://developer.apple.com/videos/play/wwdc2026/359/
- S21 What's new in Metal (WWDC26 guide): https://developer.apple.com/wwdc26/guides/metal
- S22 Apple Game Porting Toolkit (public repo): https://github.com/apple/game-porting-toolkit - official game-porting skill library reviewed from a local copy: skills `using-metalfx-temporal-upscaler` (SKILL.md + references/integration-guide.md: texture formats, ShaderWrite output requirement, Halton jitter sequences, motion-vector conventions, mip bias, troubleshooting) and `translating-to-metal4-api` (Metal 3 -> Metal 4 mapping; acceleration-structure encoder merged into compute; `supportsFamily:MTLGPUFamilyMetal4`)

Third-party (labeled; supporting only):

- S23 Xcode 26.0 beta SDK header diff for MetalFX (iOS SDK), third-party sync of Apple headers: https://github.com/dotnet/macios/wiki/MetalFX-iOS-xcode26.0-b1 - MTL4FX* protocol headers new in Xcode 26; `MTL4FXTemporalDenoisedScaler` `API_AVAILABLE(macos(26.0), ios(26.0))`, visionOS unavailable; factory `newTemporalDenoisedScalerWithDevice:compiler:`; `MTLFXFrameInterpolatorDescriptor` `denoiserScaler`/`denoiserScaler4` properties.
- S24 Verbatim transcript of S20 (WWDC26 359), third-party transcription: https://github.com/pixelfolio/WWDC26-Transcripts - quotes in section 4.2/4.3 come from this transcript of Apple's official video; the video page itself (S20) is the primary source.

Repo-internal (public, app-agnostic):

- `shim/overrides/MetalFX.m` - P1/P2/P4/FI probe and frame-interpolation design (header comment).
- `shim/overrides/Metal.m` - device enumeration and capability probes (`supportsFamily:` /
  `supportsFeatureSet:` logging with override labels).

Unresolved / not-found items collected here for honesty:

- Denoised-scaler availability asymmetry (iOS 18.0 vs macOS 26.0 for the Metal 3 variant) - as documented,
  cause unexplained.
- WWDC25 211 sample factory placement (`MTLFXTemporalScalerDescriptor`) vs current docs
  (`MTLFXTemporalDenoisedScalerDescriptor`) - discrepancy flagged.
- IFB host-side handle-population API - not enumerated on reviewed doc pages; WWDC25 211 sample uses an
  app-managed buffer.
- Metal 4 AS descriptor `usage` member placement - not enumerated on the MTL4 descriptor page.
- IFB / usage-flag / TensorOps / ML-encoder specific capability queries - none found.
- Public performance numbers for IFB, usage flags, or the 2026 upscaler redesign - none found (qualitative
  statements only).