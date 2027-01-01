# TBDR Render-Pass Audit Playbook

> **Evidence status.** This playbook was produced without a local GPU, device, or GPU trace capture.
> Every worked number below is **an arithmetic example computed from publicly documented formats and
> limits, not a local measurement** ("示例 = 基于公开文档的演算，不是本地实测" / example = computation
> based on public documentation, not local measurement). On-device measurement is the ground truth;
> treat every figure here as an estimate to be re-derived for the target device.

> **Scope.** App-agnostic: the procedure applies to any renderer ported or written for Apple Silicon.
> It describes how to audit render-pass structure and bandwidth cost on tile-based deferred rendering
> (TBDR) GPUs, and how to decide where to merge passes, use memoryless attachments, change
> load/store actions, or use programmable blending.

---

## 1. Why render-pass boundaries cost money on Apple GPUs

All Apple Silicon GPUs use TBDR, unlike the immediate-mode rendering (IMR) architecture of desktop
GPUs that most D3D12/Vulkan engines were designed for [S1]. Rendering happens in two phases per
render pass [S1]:

1. **Tiling (vertex) phase:** all vertex shaders for every draw call in the pass run first; triangles
   are binned into screen-space tiles.
2. **Rendering (fragment) phase:** all tiles execute concurrently and in no guaranteed order, each
   using fast on-chip tile memory. Within a tile, all fragment shaders for all draw calls targeting
   that tile execute against tile memory. **Only the final result is written to system memory via the
   render pass's store actions** [S1].

Consequences that drive this playbook [S1]:

- Each render-pass boundary incurs the **store actions of the ending pass + the load actions of the
  starting pass**. On IMR the same boundary is nearly free; on TBDR it is the dominant bandwidth cost.
- Overdraw is cheap (hidden-surface removal happens before fragment shading), so merging passes to
  avoid boundaries rarely costs fill rate.
- MSAA multisample data and depth/stencil intermediates can stay in tile memory (memoryless), making
  them nearly free; storing them is what costs bandwidth.

Sources: [S1] Apple GPTK skill reference, `tbdr-architecture.md` (section "How TBDR Works", "IMR vs
TBDR Comparison").

---

## 2. Cost model

### 2.1 Per-attachment actions and their bandwidth meaning

Load and store actions are set **per attachment, not per pass** — different attachments in the same
pass can use different actions [S1]. Semantics from Apple's enum documentation [S2][S3] and Apple's
Metal Programming Guide [S4]:

**Load actions** (executed per tile when the pass starts) [S1][S2]:

| Action | Meaning | System-memory traffic |
|---|---|---|
| `Clear` | attachment initialized to clear value | none (cheap) |
| `DontCare` | attachment left uninitialized | none (cheapest) |
| `Load` | tile memory populated from the existing attachment contents | **full attachment read** (expensive) |

**Store actions** (executed per tile when the pass ends) [S1][S3]:

| Action | Meaning | System-memory traffic |
|---|---|---|
| `Store` | tile memory written to the texture | **full attachment write** (expensive) |
| `DontCare` | tile memory discarded | none (cheapest) |
| `MultisampleResolve` | MSAA resolved to one sample per pixel in tile memory, resolved result written to the resolve texture, multisample data discarded | one resolved write (multisample data never leaves tile memory) |
| `StoreAndMultisampleResolve` | both the multisample data and the resolved result are stored | multisample write + resolved write |

Apple's guidance: choose load/store actions so you "avoid costly and unnecessary work at the start
(load) or end (store) of a render pass" [S4].

### 2.2 Boundary cost formula

For one render-pass boundary between pass A (ending) and pass B (starting), per attachment:

```
boundary_bytes(attachment) = store_bytes(A, attachment) + load_bytes(B, attachment)

per-action bytes = width_px x height_px x bytes_per_pixel x sample_count
```

- `Store`/`Load` counts the full attachment once; `Clear`/`DontCare` count zero [S1].
- For MSAA, `sample_count` is the sample count of that attachment (a 4x MSAA color attachment of
  RGBA16Float moves 4x the bytes of a 1x one per store/load, unless it is memoryless [S1]).
- A pass boundary between two passes that share an attachment with `Store` then `Load` costs a full
  write + a full read of that attachment; for a 4K RGBA16Float target that is **~128 MB of bandwidth
  per boundary for that one attachment alone** [S1].
- Memoryless attachments contribute zero to both sides (they exist only in tile memory) [S1][S5].

### 2.3 Reference numbers (computed from public format sizes)

4K = 3840 x 2160 = 8,294,400 pixels. Bytes per pixel come from the pixel format; the products below
are **arithmetic on public format sizes, not measurements**. Apple's GPTK reference quotes the same
rounded figures (~64 MB for 4K RGBA16Float load/store, ~32 MB for a 4K 32-bit depth buffer) [S1][S6].

| Attachment | Bytes/px | Full-frame bytes (computed) | GPTK rounded figure [S1] |
|---|---|---|---|
| 4K RGBA16Float | 8 | 66,355,200 B = 63.3 MiB | ~64 MB |
| 4K RGBA8 | 4 | 33,177,600 B = 31.6 MiB | — |
| 4K Depth32Float | 4 | 33,177,600 B = 31.6 MiB | ~32 MB |
| 4K RGBA16Float, 4x MSAA (stored) | 8 x 4 | 265,420,800 B = 253 MiB | — |
| 2048x2048 Depth32Float (shadow map) | 4 | 16,777,216 B = 16 MiB | — |
| 1920x1080 RGBA16Float (half-res) | 8 | 16,588,800 B = 15.8 MiB | — |

### 2.4 Tile size, imageblock budget, and threadgroup memory

Tile size is **not fixed**. It is determined by the total tile memory budget divided by the
per-pixel cost of all render-target attachments in the pass [S1]:

```
tile_pixels ~ budget_bytes / per_pixel_attachment_cost
per_pixel_attachment_cost =
  (sum of pixel format sizes of all non-MSAA attachments)
+ (sum of pixel format sizes of all MSAA attachments x MSAA sample count)
```

The budget is the maximum imageblock allocation size for the GPU family, published in Apple's
**Metal Feature Set Tables** [S7]. Threadgroup memory allocated for tile shaders within the pass is
**partitioned from the same budget**, further reducing available tile pixels [S1]; the Feature Set
Tables footnote 6 states the sum of imageblock and threadgroup allocations cannot exceed the maximum
total imageblock memory limit [S7].

Values read from the Metal Feature Set Tables (2026-10-23 edition) [S7]:

| Limit | Value | GPU families |
|---|---|---|
| Max explicit imageblock allocation | 32 KB | Apple4 and later |
| Max implicit imageblock allocation | 128 KB (Apple4–8) / 256 KB (Apple9–11) | Apple4 and later |
| Max explicit imageblock size per pixel per sample, multiple MRTs | 64 B | Apple4 and later |
| Max implicit imageblock size per pixel per sample, multiple MRTs | 32 B (Apple2–3) / 64 B (Apple4–6) / 128 B (Apple7 and later) | Apple2 and later |
| Max total threadgroup memory allocation | 16,352 B (Apple2) / 32 KB (Apple3 and later) | all |
| Max MSAA sample count | 4 (Apple2–9) / 8 (Apple10–11) | all |
| Max tile size, no MSAA and 2x MSAA | 32x32 | all families |
| Max tile size, 4x MSAA | 32x16 | all families |
| Max tile size, 8x MSAA | 16x16 | Apple10–11 |

You can query or override tile dimensions via `tileWidth`/`tileHeight` on the render pass descriptor
(`MTL4RenderPassDescriptor.tileWidth`/`tileHeight`: "the width/height of the tiles, in pixels, a
render pass ... applies to its attachments") [S8][S1]. The default chooses the largest tile that fits
within the imageblock limit; setting tiles larger than what fits causes attachments to spill to
device memory, which generally degrades performance — avoid unless profiling shows a net benefit
[S1].

**Worked tile-size example (computed, not measured).** Pass with one RGBA16Float color (8 B/px) +
Depth32Float (4 B/px), no MSAA, on an Apple4–Apple8 family part (implicit budget 128 KB = 131,072 B):
per-pixel cost = 12 B → 131,072 / 12 ≈ 10,922 px ≈ 104x104 candidate tile. The hardware maximum tile
without MSAA is 32x32 = 1,024 px, which costs 12,288 B ≤ budget, so the default 32x32 tile is used
[S1][S7]. With 4x MSAA on both attachments: cost = 8x4 + 4x4 = 48 B/px → 131,072 / 48 ≈ 2,730 px ≈
52x52 candidate; the 4x-MSAA maximum tile is 32x16 = 512 px = 24,576 B ≤ budget, so 32x16 is used.
Adding a tile shader that allocates threadgroup memory shrinks the budget further (footnote 6 [S7]).

Sources: [S1] GPTK `tbdr-architecture.md` ("Tile Size", footnote references); [S7] Metal Feature Set
Tables PDF, "GPU implementation limits by family" table + footnote 6; [S8] Apple
`MTL4RenderPassDescriptor` documentation.


---

## 3. Audit procedure

Five steps. Steps 1–2 need a device or a trace; if you have neither, Step 2 has a static variant
(enumerate passes from the engine's render-pass construction code) and Step 3 still works on paper.

### Step 0 — Pick a representative frame

Capture the frame that exercises the full effect stack at the target resolution (worst case for
bandwidth: all post effects on, MSAA on, highest supported render scale). One frame is enough; the
pass structure repeats every frame.

### Step 1 — Capture the frame

- **With a device on macOS 27+:** the `gpucapture` CLI (ships with macOS 27+) attaches to a running
  process or launches an executable and writes a `.gputrace`. The target must be launched with
  `MTL_CAPTURE_ENABLED=1`; for short-lived apps also set `MTLCAPTURE_WAIT_FOR_SIGNAL=1` so the
  process pauses at `MTLDevice` creation until `gpucapture start` attaches. Subcommands:
  `list`, `boundary`, `start`, `stop` [S9].
- **Alternatives:** Xcode's GPU Frame Capture [S10], or programmatic capture via
  `MTLCaptureManager` [S11].
- **No device:** skip to Step 2's static variant.

### Step 2 — List passes, attachments, and load/store actions

From a trace, use `gpudebug` (ships with macOS 27+; drive it non-interactively with `list`, `go`,
`info`, `fetch`) [S12] or Xcode's Metal frame capture [S13]. Record one row per render pass:

```
| # | Pass name | Attachments: format x dims x samples, storage mode | Load action(s) | Store action(s) | Resolve texture | Draw count | Read by a later pass? (which, as what) | Dependency class |
```

- *Dependency class* per shared attachment: `tile-local` (consumer reads the same pixel or a
  within-tile neighborhood), `cross-tile` (consumer reads pixels produced by other tiles — screen-space
  effects, blur, temporal), or `none` (attachment dead after the pass).
- **Static variant (no trace):** enumerate render-pass construction in the engine code. For ports,
  the cross-API translation tables show what each source-API construct becomes: `OMSetRenderTargets` /
  `vkCmdBeginRenderPass` → a render encoder (render targets are pass-level state);
  `DiscardResource` → `MTLStoreActionDontCare`; `ResolveSubresource` →
  `MTLStoreActionMultisampleResolve`; Vulkan subpass dependencies → load/store actions plus
  programmable blending; `vkCmdNextSubpass` → programmable blending preferred over splitting [S14].

### Step 3 — Estimate bandwidth per boundary

For every adjacent pass pair, apply the §2.2 formula to each attachment crossed by the boundary:

```
per-action bytes = width x height x bytes_per_pixel x sample_count
boundary bytes   = store_bytes(ending pass) + load_bytes(starting pass)
```

Sum per frame and rank boundaries by bytes. A boundary that stores then loads the same attachment is
the prime suspect; a boundary whose attachments are all `Clear`/`DontCare` on both sides is already
optimal.

### Step 4 — Propose changes, with data dependencies stated

For each expensive boundary, walk the §5 decision checklist. Every proposed change must record its
data-dependency justification (why the read is tile-local, or why the boundary is unavoidable).
Remember the hard constraints in §6 before merging anything.

### Step 5 — Verify

Restructure, re-capture, re-run Steps 2–3, and compare pass count and boundary bytes. Correctness:
bad load/store actions show up immediately as visual artifacts (fuchsia/checkerboard) in frame
capture [S15], and Metal validation catches invalid encoder usage. Final ground truth is on-device
measurement (GPU counters, frame time) — not available in the authoring environment for this
document, so all figures here remain estimates.

---

## 4. Worked example — 4K pass chain (computed from public documentation, NOT measured)

> **示例 = 基于公开文档的演算，不是本地实测。** Assumptions (all typical of a ported IMR-style
> engine; none is measured here): target 3840x2160; pixel formats as listed; every attachment
> `Store`d at pass end and `Load`ed where the next pass reads it (the unoptimized default a naive
> D3D12/Vulkan port produces); no memoryless anywhere; no MSAA in the baseline (MSAA variant noted).

Pass chain:

| Pass | What it does | Attachments |
|---|---|---|
| P1 shadow | depth-only, 2048x2048 | Depth32Float (16 MiB) |
| P2 G-buffer | writes material data | MRT0 albedo RGBA8, MRT1 normal RGBA16Float, depth Depth32Float (all 4K) |
| P3 deferred lighting | samples P2 RTs as textures, lights scene | writes scene color RGBA16Float (4K) |
| P4 bloom downsample | 2:1 downsample of scene color | writes half-res RGBA16Float (15.8 MiB) |
| P5/P6 blur H/V | separable blur, ping-pong | half-res RGBA16Float in/out |
| P7 composite/tonemap | scene color + bloom → drawable | writes drawable |

Boundary costs (one-way per attachment; computed with §2.2):

| Boundary | Store side (MiB) | Load side (MiB) | Boundary total (MiB) |
|---|---|---|---|
| P1→P2 | shadow depth 16.0 | G-buffer cleared → 0 | 16.0 |
| P2→P3 | albedo 31.6 + normal 63.3 + depth 31.6 = 126.5 | albedo + normal loaded = 94.9 | 221.5 |
| P3→P4 | scene color 63.3 | bloom input 63.3 | 126.6 |
| P4→P5 | half-res 15.8 | blur-H input 15.8 | 31.6 |
| P5→P6 | 15.8 | 15.8 | 31.6 |
| P6→P7 | 15.8 | composite input 15.8 | 31.6 |
| **Frame total** | | | **≈ 459 MiB** |

Optimizations available under the §5 checklist (computed savings):

1. **Depth memoryless + `DontCare` store (P2):** the depth buffer is not read after P2 →
   `StorageModeMemoryless`, store `DontCare`. Saves the 31.6 MiB depth store at P2→P3 (and any depth
   load later). [S1][S5]
2. **Merge P2+P3 into one pass (single-pass deferred):** P3 reads albedo/normal at the *same pixel*
   P2 wrote — a tile-local dependency. Write the G-buffer to memoryless attachments and consume it
   in the same pass via programmable blending (`[[color(N)]]` fragment input) — zero system-memory
   traffic for the G-buffer. Saves the whole 221.5 MiB P2→P3 boundary. [S1][S17]
3. **MSAA variant:** with 4x MSAA, if the multisample attachments were stored and re-loaded across
   boundaries they would move 4x the 1x bytes per action (a stored+loaded 4x albedo+normal pair alone
   is ≈ 759 MiB per boundary, computed). Instead keep the MSAA attachment memoryless and use
   `MultisampleResolve` as the store action: resolve happens in tile memory, only the resolved 1x
   result is written. MSAA becomes nearly free. [S1][S3]
4. **What cannot be merged here:** P1 (shadow) targets a disjoint texture set — inherently separate
   [S1]. P4–P6 (downsample/blur) read neighbor pixels beyond the current pixel, i.e. cross-tile
   dependencies — those boundaries are required unless the effects are restructured [S1].

Net for this example: optimizations 1+2 remove ≈ 253 MiB of the ≈ 459 MiB (≈ 55%, computed), with
MSAA kept nearly free by 3. Actual savings depend on the engine's real dependency graph.


---

## 5. Decision checklist

### When to merge passes

Merge two adjacent passes only when **all** hold:

- [ ] They target the same (or mergeable) sets of attachments.
- [ ] Every data dependency between them is **tile-local**: the consumer reads the same pixel it
      wrote (programmable blending / imageblock readback) or a neighborhood guaranteed to stay inside
      one GPU tile (tile shaders / imageblocks).
- [ ] Neither pass needs to sample a render target as a texture *while also rendering to it* outside
      the current tile.
- [ ] No cross-tile fragment-to-fragment dependency exists between them.

Prime candidates: G-buffer + same-pixel deferred lighting; per-tile post effects; folding an MSAA
resolve into the producing pass via `MultisampleResolve` [S1]. A single pass with many draw calls is
cheaper than many small passes when dependencies allow — all draws share tile memory with no
store/load between them [S1].

### When you cannot merge

- The consumer reads pixels produced by **other tiles** (screen-space reflections/AO, blur, bloom,
  temporal accumulation, denoisers): reading another tile's output mid-pass is a race condition —
  split with an inter-pass barrier [S1].
- A pass reads a render target as a texture **while rendering to it** (feedback): restructure with
  programmable blending (tile-local only) or split into multiple passes [S1].
- Passes target **entirely different texture sets** (shadow maps vs scene color): inherently separate;
  merging does not help [S1].
- A **fragment-to-fragment dependency crosses tiles** (the TBDR Fragment constraint): mid-pass
  cross-tile synchronization is impossible; barrier encodings snap to the nearest valid point
  (typically a pass boundary) and give only a coarser guarantee. Split into separate passes with
  inter-pass barriers [S1][S16].

### When to use memoryless (`StorageModeMemoryless`)

- [ ] The attachment is **not read after the producing pass ends** — no later pass samples it, no CPU
      readback, no compute consumption afterwards.
- Typical: depth/stencil not needed past the pass, MSAA multisample textures resolved in-pass,
      G-buffer attachments consumed within the same pass [S1].
- Memoryless resources exist only in tile memory, only during a render pass, and cannot be accessed
  via `MTLLoad`/`MTLStore`; Apple explicitly names depth and multisample attachments as the typical
  memoryless cases [S5]. A 4K 32-bit depth buffer avoids ~32 MB of bandwidth per frame by not
  storing [S1][S6].
- Consequences: zero system memory and zero bandwidth — but also no texture sampling in later passes,
  no heap aliasing, no persistence beyond the pass.

### When to use programmable blending

- [ ] You need **read-after-write within the same pass** at the same pixel or within-tile neighborhood.
- Fragment input `[[color(N)]]` reads the current tile's own pixel values from tile memory at zero
  bandwidth cost — the only safe way to read render-target contents inside a render pass [S1][S17].
- Enables single-pass deferred rendering: G-buffer attachments written and consumed in the same pass
  with memoryless storage [S1].
- Vulkan-subpass analogue: subpass dependencies map to load/store actions plus programmable blending;
  `vkCmdNextSubpass` maps to programmable blending preferred over splitting the pass [S14].

### Load/store action changes (per attachment)

- [ ] Pass overwrites the whole attachment → `Clear` or `DontCare` instead of `Load`.
- [ ] Attachment not read after the pass → `DontCare` store (and consider memoryless).
- [ ] MSAA → memoryless multisample attachment + `MultisampleResolve` store with a separate
      non-multisampled resolve texture; avoid `StoreAndMultisampleResolve` unless the multisample data
      is genuinely needed later [S1][S3].
- [ ] `Load` only when prior contents must be preserved (incremental rendering, subregion draws)
      [S1].
- Remember: actions are per attachment; mixing `DontCare` transient attachments with persistent ones
  in one pass is the intended optimization [S1].

### Tile-size overrides

- Only override `tileWidth`/`tileHeight` when profiling shows a net benefit; oversized tiles spill
  attachments to device memory and generally hurt [S1][S8].

---

## 6. Limitations and hard constraints

1. **No cross-tile reads within a pass.** All tiles execute concurrently and modify their portions of
   the targets simultaneously; reading another tile's output is a race condition. Mid-pass pixel reads
   are only safe via programmable blending of the current tile [S1].
2. **No cross-tile fragment synchronization (TBDR Fragment constraint).** You cannot issue an
   intra-pass barrier waiting for fragment output from other tiles; barrier encodings may be legal but
   snap to the nearest valid point (usually a pass boundary). Full-framebuffer fragment output
   requires separate passes with inter-pass barriers [S1][S16].
3. **Feedback loops** (read + write the same attachment) require programmable blending (current tile
   only) or restructuring into multiple passes [S1].
4. **Tile-shader threadgroup memory budget.** Threadgroup memory for tile shaders is partitioned from
   the same imageblock budget as render-target tiles (Feature Set Tables footnote 6 [S7]); each tile
   shader dispatch grid inherits the memory state left by the previous dispatch on the same tile,
   which enables cheap forward communication but consumes the budget [S1]. Max total threadgroup
   memory allocation is 32 KB on Apple3+ families [S7].
5. **Aliasing.** Heap aliasing (placing resources at the same offset range in an `MTLHeap`) implicitly
   aliases underlying memory; aliased resources must have non-overlapping lifetimes and need a
   device-visibility barrier between the outgoing resource's writer and the incoming resource's
   reader/writer; the heavier `ResourceAlias` visibility is reserved for placement-sparse resources.
   Memoryless attachments have no device memory and cannot participate in heap aliasing. When an audit
   finds an attachment aliased elsewhere, its lifetime assumptions must be re-checked before changing
   storage modes or merging passes around it [S18].
6. **Per-family caps.** MSAA sample count (4 vs 8), maximum tile size per MSAA level, and imageblock
   per-pixel-per-sample caps for multiple MRTs (32/64/128 B) vary by GPU family — check the target
   family's row in the Metal Feature Set Tables before relying on a structure [S7].
7. **Estimate, not measurement.** Bytes-per-attachment figures are arithmetic on public format sizes.
   Real traffic also depends on lossless GPU compression (which extra texture usage flags such as
   `ShaderWrite` can disable [S6]), tile scheduling, and the device. Re-derive on hardware.
8. **No local capture in this environment.** The authoring environment has no GPU/device, so no
   `.gputrace` was captured and no on-device counters were read; Step 1/5 of the procedure require
   hardware.

---

## 7. Sources

All sources are public. [S1] is the primary reference for the cost model, patterns, and constraints;
Apple documentation pages [S2]–[S8], [S10], [S11], [S13], [S17] are first-party API/spec references.

- **[S1]** Apple, Game Porting Toolkit skill reference — `tbdr-architecture.md` (TBDR phases, tile
  size formula, bandwidth cost model, efficient/costly patterns, hard constraints, workload
  reasoning steps): https://github.com/apple/game-porting-toolkit/blob/main/game-porting-skills/skills/translating-to-metal4-api/references/tbdr-architecture.md
- **[S2]** Apple, `MTLLoadAction` (clear/load/dontCare semantics):
  https://developer.apple.com/documentation/metal/mtlloadaction
- **[S3]** Apple, `MTLStoreAction` (store/dontCare/multisampleResolve/storeAndMultisampleResolve):
  https://developer.apple.com/documentation/metal/mtlstoreaction
- **[S4]** Apple, Metal Programming Guide — *Setting load and store actions*:
  https://developer.apple.com/documentation/Metal/setting-load-and-store-actions
- **[S5]** Apple, `MTLResourceOptions.storageModeMemoryless` (tile memory, temporary during a pass,
  depth/multisample examples):
  https://developer.apple.com/documentation/metal/mtlresourceoptions/storagemodememoryless
- **[S6]** Apple, Game Porting Toolkit skill reference — `storage-and-upload.md` (memoryless for
  tile-only intermediates, "4K depth: 32MB → ~0"; bandwidth-compression notes):
  https://github.com/apple/game-porting-toolkit/blob/main/game-porting-skills/skills/managing-metal4-resources/references/storage-and-upload.md
- **[S7]** Apple, *Metal Feature Set Tables* (PDF, 2026-10-23 edition; imageblock allocation limits,
  threadgroup memory, tile sizes, MSAA caps, footnote 6):
  https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf
- **[S8]** Apple, `MTL4RenderPassDescriptor` (`tileWidth`/`tileHeight`):
  https://developer.apple.com/documentation/metal/mtl4renderpassdescriptor
- **[S9]** Apple, Game Porting Toolkit skill reference — `using-gpucapture/SKILL.md` (gpucapture CLI,
  `MTL_CAPTURE_ENABLED=1`, subcommands):
  https://github.com/apple/game-porting-toolkit/blob/main/game-porting-skills/skills/using-gpucapture/SKILL.md
- **[S10]** Apple, *Capturing a Metal workload in Xcode*:
  https://developer.apple.com/documentation/xcode/capturing-a-metal-workload-in-xcode
- **[S11]** Apple, *Capturing a Metal workload programmatically* (`MTLCaptureManager`):
  https://developer.apple.com/documentation/xcode/capturing-a-metal-workload-programmatically
- **[S12]** Apple, Game Porting Toolkit skill reference — `using-gpudebug/SKILL.md` (gpudebug trace
  inspection, non-interactive usage):
  https://github.com/apple/game-porting-toolkit/blob/main/game-porting-skills/skills/using-gpudebug/SKILL.md
- **[S13]** Apple, *Analyzing your Metal workload* (Xcode Metal frame capture):
  https://developer.apple.com/documentation/Xcode/Analyzing-your-Metal-workload
- **[S14]** Apple, Game Porting Toolkit skill reference — `cross-api-translation.md` (render-pass/clear
  and subpass mappings, encoder-collapse performance hints):
  https://github.com/apple/game-porting-toolkit/blob/main/game-porting-skills/skills/translating-to-metal4-api/references/cross-api-translation.md
- **[S15]** Apple, Game Porting Toolkit skill reference — `translating-to-metal4-api/SKILL.md`
  (visual validation of load/store actions; TBDR pointer to [S1]):
  https://github.com/apple/game-porting-toolkit/blob/main/game-porting-skills/skills/translating-to-metal4-api/SKILL.md
- **[S16]** Apple, Game Porting Toolkit skill reference — `managing-metal4-synchronization/SKILL.md`
  (TBDR Fragment constraint, barrier translation):
  https://github.com/apple/game-porting-toolkit/blob/main/game-porting-skills/skills/managing-metal4-synchronization/SKILL.md
- **[S17]** Apple, *Metal Shading Language Specification* (PDF) — §2.11 Imageblocks, §4.5 Threadgroup
  Imageblock Address Space, §5.6 Imageblock Attributes (`[[color(m)]]` fragment input/output,
  `[[imageblock_data]]`):
  https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf
- **[S18]** Apple, Game Porting Toolkit skill reference — `heaps-views.md` (heap aliasing rules and
  required barriers):
  https://github.com/apple/game-porting-toolkit/blob/main/game-porting-skills/skills/managing-metal4-resources/references/heaps-views.md
- **Supplementary** Apple, WWDC19 session 606 *Delivering Optimized Metal Apps and Games* (video;
  game-oriented render-pass and multisample-attachment guidance):
  https://developer.apple.com/videos/play/wwdc2019/606/

