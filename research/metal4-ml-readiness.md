# Metal 4 机器学习与张量就绪度调研（决策 memo）

> 调研日期：2027-01-01。范围：Metal 4 的机器学习路径（ML 命令编码器、MTLTensor、TensorOps/Shader ML）及其在本项目（macOS 应用经兼容层运行于 iPad）语境下的可行性。
> 证据标准：以 Apple 一手来源为主（官方文档符号页、官方示例指南、WWDC 官方会话页、Metal Feature Set Tables PDF、Apple 官方 GitHub 仓库），逐条标注 URL；无法验证的标注「推测/未找到」。本文不含任何具体应用名或私有信息。

## 0. 结论速览（Go/No-Go）

- **兼容层：现阶段 No-Go（不主动实现）**。Metal 4 的 ML API（MTLTensor、MTL4MachineLearningCommandEncoder 等）是系统框架符号，iPadOS 26/27 已随系统提供；链接这些 API 的应用在目标系统上可直接运行，兼容层无需翻译。当前没有目标应用使用它们（见 §6），主动实现只会增加维护面。已有工作（Metal 4 检测矩阵、MetalFX 变体探针，见仓库提交 9fcc40e、cc649ea）保持「观测/透传」策略即可。
- **转换/工具链：条件性 Go**。仅当目标应用自带 Core ML 资产（.mlpackage/.mtlpackage）且需要离线重打包时，才在 macOS 侧引入 metal-package-builder 流程；工具链全部在 macOS 侧（§7 前置条件）。
- **硬件门槛：目标设备（M5 类，Apple10 GPU 家族）全覆盖**。Feature Set Tables 把「Machine learning encoding」「Tensors」列为 Metal 4 / Apple7（M1、A14）起可用；神经加速器为 Apple10 家族（M5 系列、A19 系列）及以后每个 shader core 内置。M6 系列对应 Apple11（表内已列出，属未来代际）。
- **触发条件与行动清单见 §7**；未验证项与缺口见 §8。

## 1. API 面盘点（逐条一手来源）

### 1.1 MTLTensor：多维张量资源

- 定义：「A resource representing a multi-dimensional array that you can use with machine learning workloads.」可用性 iOS/iPadOS/macCatalyst/macOS/tvOS/visionOS 26.0+。来源：<https://developer.apple.com/documentation/metal/mtltensor>
- 协议属性：auxiliaryPlanes、buffer（可空，包装既有 buffer 时非空）、bufferOffset、dataType、dimensions、gpuResourceID（存进参数缓冲区的 GPU 句柄）、strides、usage；拷贝方法 getBytes/replace（按 sliceOrigin/sliceDimensions 切片读写）。来源同上。
- 描述符 MTLTensorDescriptor（26.0+）：auxiliaryPlanes、cpuCacheMode、dataType、dimensions、hazardTrackingMode、storageMode、strides、usage。来源：<https://developer.apple.com/documentation/metal/mtltensordescriptor>
- usage 取值（26.0+）：compute、machineLearning、render。来源：<https://developer.apple.com/documentation/metal/mtltensorusage>
- 创建（26.0+）：MTLDevice.makeTensor(descriptor:)（不透明布局，官方示例指南称性能最佳）、makeTensor(descriptor:attachments:)（逐平面 buffer 背衬）、tensorSizeAndAlign(descriptor:)（估算放入 buffer 所需尺寸/对齐）；MTLBuffer.makeTensor(descriptor:offset:)（单平面、与 buffer 共享存储）。来源：<https://developer.apple.com/documentation/metal/mtldevice>、<https://developer.apple.com/documentation/metal/mtlbuffer>
- WWDC25 Session 262 补充：从 device 创建得到优化布局；从 MTLBuffer 创建需自行声明 strides（最内层 stride 恒为 1）。来源：<https://developer.apple.com/videos/play/wwdc2025/262/>（章节 2:52「Meet tensors」）。

### 1.2 数据类型与 2026 量化/scale plane

- MTLTensorDataType（26.0+ 枚举）：float16、float32、bfloat16、int8/16/32、uint8/16/32，以及 int2、int4、uint2、uint4、metalFloat4E2M1、metalFloat8E4M3、metalFloat8E5M2、metalFloat8UE8M0、none。来源：<https://developer.apple.com/documentation/metal/mtltensordatatype>
- 代际口径：WWDC26 Session 330 页面描述确认量化格式与 Neural Accelerators 为 2026 主题；「4/8 位整数类型随 macOS/iOS 26 的更新加入、4/8 位浮点与 2 位整数与 E8M0 为 27 新增」出自该会话讲解音频（本次抓取的页面文本未含逐字稿，标注为转述，见 §8）。来源：<https://developer.apple.com/videos/play/wwdc2026/330/>
- 辅助平面（scale plane）：MTLTensorAuxiliaryPlaneDescriptor（**27.0+**）——配置辅助平面的 dataType 与 blockFactors（每个辅助平面对应多少数据平面元素），「attach 到 MTLTensor 之前」使用；经 MTLTensorAuxiliaryPlaneDescriptorMap 挂到描述符的 auxiliaryPlanes。来源：<https://developer.apple.com/documentation/metal/mtltensorauxiliaryplanedescriptor>、<https://developer.apple.com/videos/play/wwdc2026/330/>（示例代码：planeDesc.dataType = MTLTensorDataTypeMetalFloat8UE8M0，blockFactors = {32, 1}，setDescriptor:forPlane:MTLTensorPlaneTypeScales）。
- 平面类型：MTLTensorPlaneType——data（「The main data plane, which every tensor has」）、scales（「The auxiliary plane that stores scale factors for elements in the data plane」）。来源：<https://developer.apple.com/documentation/metal/mtltensorplanetype>
- MSL 侧对应（WWDC26 330 示例）：tensor_blockwise<tensor_plane_scales, device metal_fp8_ue8m0_format, 32, 1> 作 scale 平面别名；tensor<device metal_fp8_e4m3_format, dextents<int, 2>, tensor_handle, scales_plane>（buffer 绑定）与 tensor_inline 变体（栈上从 buffer 指针构造）。来源：<https://developer.apple.com/videos/play/wwdc2026/330/>
- 张量限制表（Feature Set Tables，2026-10-23 版，第 17 页）：rank 1…16；按数据类型给出行大小/行跨距/切片/缓冲偏移对齐（量化类型多为 128 字节缓冲偏移对齐、支持 block scaling）；block scale 数据类型 MetalFloat8UE8M0 专用于 MTLTensorPlaneType.scales 辅助平面（其 rank/行大小/行跨距由数据平面配置隐含）。脚注：usage 含 MTLTensorUsageMachineLearning 时，行跨距须为 64 字节/元素大小 的倍数、缓冲偏移须为 64 字节的倍数。来源：<https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf>

### 1.3 ML 命令编码器与管线状态

- MTL4MachineLearningCommandEncoder（26.0+）：「Encodes machine learning model inference commands for a single pass.」方法：setPipelineState(anyMTL4MachineLearningPipelineState)、setArgumentTable((anyMTL4ArgumentTable)?)、dispatchNetwork(intermediatesHeap: anyMTLHeap)。「The dispatch method applies to the machine stage of a machine learning pass.」来源：<https://developer.apple.com/documentation/metal/mtl4machinelearningcommandencoder>
- 工厂方法：MTL4CommandBuffer.makeMachineLearningCommandEncoder()（Objective-C 为 machineLearningCommandEncoder，WWDC25 262 示例同）。来源：<https://developer.apple.com/documentation/metal/mtl4commandbuffer/makeMachineLearningCommandEncoder()>、<https://developer.apple.com/videos/play/wwdc2025/262/>
- MTL4MachineLearningPipelineDescriptor（26.0+）：machineLearningFunctionDescriptor（MTL4FunctionDescriptor）、inputDimensions(bufferIndex:)/setInputDimensions(_:atBufferIndex:)（动态输入尺寸）、options（MTL4PipelineOptions）。来源：<https://developer.apple.com/documentation/metal/mtl4machinelearningpipelinedescriptor>
- MTL4MachineLearningPipelineState（26.0+）：device、**intermediatesHeapSize**（「Obtain the size of the heap, in bytes, this pipeline requires during the execution.」）、label、reflection。来源：<https://developer.apple.com/documentation/metal/mtl4machinelearningpipelinestate>
- MTL4MachineLearningPipelineReflection（26.0+）：bindings: [any MTLBinding]——「Describes every input and output of the pipeline.」（本页仅确认此成员，其余成员未确认，见 §8）。来源：<https://developer.apple.com/documentation/metal/mtl4machinelearningpipelinereflection>
- 编译入口：MTL4Compiler.newMachineLearningPipelineStateWithDescriptor:error:（另有 completionHandler 异步变体）。来源：<https://developer.apple.com/documentation/metal/mtl4compiler>
- 反射开关：MTL4PipelineOptions.shaderReflection（「Controls whether to include Metal shader reflection in this pipeline.」）；MTL4ShaderReflection.bindingInfo（「Requests reflection information for bindings.」）。示例指南用 shaderReflection = MTL4ShaderReflectionBindingInfo 打开张量绑定信息。来源：<https://developer.apple.com/documentation/metal/mtl4pipelineoptions>、<https://developer.apple.com/documentation/metal/mtl4shaderreflection/bindinginfo>、<https://developer.apple.com/documentation/metal/running-a-machine-learning-model-on-the-gpu-timeline>
- 绑定类型：MTLBindingType.tensor（「A binding point for a tensor.」）；MTLTensorBinding 协议（26.0+）：auxiliaryPlanes、dimensions、indexType、tensorDataType。来源：<https://developer.apple.com/documentation/metal/mtlbindingtype/tensor>、<https://developer.apple.com/documentation/metal/mtltensorbinding>

### 1.4 同步：MTLStageMachineLearning

- MTLStages.machineLearning / MTLStageMachineLearning（26.0+）：「Represents all machine learning network dispatch operations.」MTLStages 页明确「MTL4MachineLearningCommandEncoder instances encode passes that run machine learning stages.」来源：<https://developer.apple.com/documentation/metal/mtlstages>、<https://developer.apple.com/documentation/metal/mtlstages/machinelearning>
- WWDC25 262 逐字（官方会话页转录）：「To synchronize MTL4MachineLearningCommandEncoder dispatches, you can use standard Metal 4 synchronization primitives such as MTLBarriers and MTLFences. The new MTLStageMachineLearning is used to identify ML workloads in barriers. For example, to make your rendering work wait on outputs produced by a network, you could use a barrier between the appropriate render stage and the machine learning stage.」示例调用：barrierAfterStages:MTLStageMachineLearning beforeQueueStages:MTLStageVertex visibilityOptions:MTL4VisibilityOptionDevice。来源：<https://developer.apple.com/videos/play/wwdc2025/262/>
- 同会话：网络处理期间渲染器可并行派发其他渲染任务，合成最终帧前再等神经结果；不依赖 ML 输出的工作可并行推进。来源同上。
- 等待完成（官方示例）：队列上 signalEvent 递增 MTLSharedEvent，应用 waitUntilSignaledValue:timeoutMS: 等待；随后用张量 getBytes 读回。来源：<https://developer.apple.com/documentation/metal/running-a-machine-learning-model-on-the-gpu-timeline>

### 1.5 Shader ML / TensorOps / 神经加速器

- 官方示例指南「Running inline ML operations in a shader with Metal 4」（macOS 26.0+，Xcode 26.0+）：MSL 4 张量参数 tensor<device half, dextents<int, 2>>；slice<静态/动态 extent> 切块；matmul2d_descriptor(TileSize, TileSize, dynamic_length_v<int>) 配置；matmul2d<descriptor, execution_simdgroups<4>> 指定执行范围；get_destination_cooperative_tensor 把结果留在寄存器（cooperative tensor，避免写回 device/threadgroup 内存）；run() 执行；逐元素后处理（示例 relu）；store() 写回目标张量切片。来源：<https://developer.apple.com/documentation/metal/running-inline-ml-operations-in-a-shader-with-metal-4>
- **神经加速器**（同指南逐字）：「For GPUs in the MTLGPUFamily.apple10 GPU family, and later, each core has a neural accelerator that improves runtime performance by running tensor operations directly in hardware.」来源同上；家族映射（M5 系列、A19 系列 = Apple10）见 <https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf>（Metal GPUs 表）。MTLGPUFamily.apple10 符号存在（26.0+）：<https://developer.apple.com/documentation/metal/mtlgpufamily/apple10>；MTLGPUFamilyMetal4（26.0+）：<https://developer.apple.com/documentation/metal/mtlgpufamily/metal4>。
- WWDC26 Session 330「Optimize custom machine learning operations with Metal tensors」：页面描述「…take advantage of Neural Accelerators in Apple M5 and A19 GPUs」；内容含量化 matmul（TensorOps 自动反量化）、多平面张量、Flash Attention 类融合内核（cooperative tensor 直接作 matmul 输入：get_left_input_cooperative_tensor、is_compatible_as_left_input；get_row_reduction_destination_cooperative_tensor、reduce_rows、map_iterator）、自定义算子接入 Core AI。来源：<https://developer.apple.com/videos/play/wwdc2026/330/>
- WWDC25 262：Shader ML 把小型网络嵌进现有 shader；神经材质压缩示例「up to 50% compression when compared to block compressed formats」（内存与磁盘各半）；MSL 用 metal_tensor/MetalPerformancePrimitives 头、tensor 参数走 buffer 绑定槽、inline tensor、mpp::matmul2d_descriptor(M, N, K, leftTranspose, rightTranspose, reducedPrecision) 与 execution_thread（单线程执行范围；数据发散控制流下必须用单线程，否则结果未定义——此句为 WWDC25 262 讲解口径）。来源：<https://developer.apple.com/videos/play/wwdc2025/262/>
- 张量操作的规范参考：Metal Shading Language Specification 第 7.2 节（示例指南明确指向）。来源：<https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf>
- 调试（WWDC25 262 章节 20:26）：GPU trace + Dependency Viewer 检查同步、检查 ML 编码器输入/输出张量、ML Network Debugger 可视化网络结构（PyTorch→Core ML→MTLPackage 链路）定位问题算子。来源：<https://developer.apple.com/videos/play/wwdc2025/262/>

## 2. 模型转换路径（离线，macOS 侧）

1. **产出 Core ML MLProgram**：用 coremltools 从 PyTorch 等导出，convert_to='mlprogram'（WWDC25 262 示例：ct.convert(model, inputs=[...], outputs=[...], convert_to='mlprogram', minimum_deployment_target=ct.target.macOS16)）。来源：<https://developer.apple.com/videos/play/wwdc2025/262/>（约 9:08 处代码）。
2. **转 Metal package**：官方示例指南逐字命令：`xcrun metal-package-builder -ml ./path/to/model.mlpackage -o ./output/path/to/ml-model.mtlpackage`。「Metal packages provide an entry point to the model within it that a Metal device can run.」来源：<https://developer.apple.com/documentation/metal/running-a-machine-learning-model-on-the-gpu-timeline>
3. **MTLPackage 语义**（WWDC25 262 逐字）：「A MTLPackage is a container for one or more functions that each represent an ML network, that you can use in Metal to execute machine learning work. This format is optimized for loading and execution with Metal.」入口函数通常名为 main。来源：<https://developer.apple.com/videos/play/wwdc2025/262/>
4. **工具分发**：metal-package-builder 经 xcrun 调用，随 Metal 工具链分发（Apple 开发者论坛有用户以 xcrun --sdk macosx --find metal-package-builder 在已装工具链中定位到它；另有报错显示其位于 MetalToolchain 资产内）。**未找到公开独立仓库**（GitHub 检索无匹配，标注为未找到）。来源：<https://developer.apple.com/forums/thread/806361>、<https://developer.apple.com/forums/tags/compiler>
5. 替代路径（WWDC26 359）：训练好的网络（示例为神经色调映射）可导出为 Metal Performance Shaders Graph 后在 Metal 4 命令缓冲区内执行——即 ML 编码器之外还有 MPS Graph 一条部署路径。来源：<https://developer.apple.com/videos/play/wwdc2026/359/>（章节 9:57）。

## 3. 运行期加载与执行路径（官方示例指南逐步核实）

来源：<https://developer.apple.com/documentation/metal/running-a-machine-learning-model-on-the-gpu-timeline>（macOS 26.0+，Xcode 26.2+ 示例）；WWDC25 262 运行期代码同构：<https://developer.apple.com/videos/play/wwdc2025/262/>。

1. **加载包为库**：library = [device newLibraryWithURL:@"myNetwork.mtlpackage"];（WWDC25 262 逐字；注意 URL 需为 file:/// 形式，论坛 806361 的常见错误）。
2. **取函数反射**：functionReflection = [library reflectionForFunctionWithName:@"main"];（示例指南：「Metal packages for ML models designate a main function as the entry point」）。
3. **函数描述符**：MTL4LibraryFunctionDescriptor，name = @"main"，library = library。
4. **管线描述符**：MTL4MachineLearningPipelineDescriptor.machineLearningFunctionDescriptor = functionDescriptor；options.shaderReflection = MTL4ShaderReflectionBindingInfo（打开张量绑定反射）。
5. **动态输入尺寸**：对每个输入 binding 调 [pipelineDescriptor setInputDimensions:extents atBufferIndex:binding.index]（MTLTensorExtents 最内维在前；示例按名称排序绑定以对应矩阵）。模型为动态形状时必须在建管线状态时选定具体尺寸。
6. **编译管线状态**：state = [compiler newMachineLearningPipelineStateWithDescriptor:pipelineDescriptor error:&error];（MTL4Compiler，26.0+）。
7. **提取张量绑定**：遍历 state.reflection.bindings，过滤 binding.type == MTLBindingTypeTensor，得 MTLTensorBinding（name/index/dimensions/tensorDataType；绑定顺序不保证，按 name 匹配）。
8. **建张量**：MTLTensorDescriptor.usage = MTLTensorUsageMachineLearning，dimensions/dataType 取自绑定；[device newTensorWithDescriptor:error:]。示例对动态形状维度（哨兵值 -1）直接拒绝——即运行期张量需静态形状。
9. **填充输入**：[tensor replaceSliceOrigin:zero sliceDimensions:dims withBytes:ptr strides:strides];（CPU 内存→张量切片）。
10. **绑定到参数表**：[argumentTable setResource:tensor.gpuResourceID atBufferIndex:binding.index];（张量经 gpuResourceID 进入 MTL4ArgumentTable；ML 编码器绑定的是参数表而非逐槽 setTensor——示例指南与 WWDC25 262 一致）。
11. **intermediate 堆**：MTLHeapDescriptor.type = MTLHeapTypePlacement，size = pipelineState.intermediatesHeapSize，[device newHeapWithDescriptor:]。「Each machine learning encoder needs a heap that supports the MTLHeapTypePlacement option. An encoder creates the intermediate resources it needs from this heap as it encodes a machine learning pass.」
12. **编码**：[commandBuffer beginCommandBufferWithAllocator:] → [commandBuffer useResidencySet:] → encoder = [commandBuffer machineLearningCommandEncoder] → setArgumentTable → setPipelineState → [encoder dispatchNetworkWithIntermediatesHeap:heap] → endEncoding → endCommandBuffer → [queue commit:&commandBuffer count:1]。
13. **等待与读回**：队列 signalEvent（MTLSharedEvent）→ waitUntilSignaledValue:timeoutMS: → [tensor getBytes:strides:fromSliceOrigin:sliceDimensions:]。

## 4. 硬件与系统门槛

- **特性可用性**（Feature Set Tables，2026-10-23 版，「Metal feature availability by GPU family」表）：「Machine learning encoding — Metal 4 — Apple7」「Tensors — Metal 4 — Apple7」；同表 Argument tables、Command allocators、Command barriers、Dedicated compilation contexts 等 Metal 4 基础项亦为 Apple7。来源：<https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf>
- **GPU→家族映射**（同表 Metal GPUs 页）：A14 Bionic = Apple7；A17 Pro、A18 系列 = Apple9；**A19 系列 = Apple10**；M1 = Apple7、M2 = Apple8、M3/M4 = Apple9、**M5 系列 = Apple10**、M6 系列 = Apple11（均标 Metal 3 & 4）。来源同上。
- **神经加速器**：Apple10 家族及以后每个 shader core 内置（§1.5 引文）；WWDC26 330 页面描述点名 M5 与 A19；WWDC26 Metal guide（What's new in Metal）：「Leverage native support in Metal performance primitives to efficiently compress weights and take advantage of the Neural Accelerators on the M5 Pro and M5 Max.」同页另述重设计 MetalFX 时域上采样器在 M5 Pro/Max 同时用 Neural Engine 与 Neural Accelerators（属 MetalFX 路径，非 TensorOps）。来源：<https://developer.apple.com/wwdc26/guides/metal>
- **系统版本**：MTLTensor/ML 编码器/管线状态/反射/MTLStageMachineLearning/MTLGPUFamilyMetal4 均 26.0+；MTLTensorAuxiliaryPlaneDescriptor 27.0+；示例工具：GPU timeline ML 示例标 Xcode 26.2+，inline ML 示例标 Xcode 26.0+。来源：各符号页与示例指南页眉（§1 已逐条列出）。
- **张量对齐细则**：见 §1.2 末（ML usage 的 64 字节倍数要求）。来源：<https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf> 第 17 页脚注。

## 5. 与现有兼容层的关系（仓库现状）

- 仓库已有 Metal 4 检测矩阵（提交 9fcc40e）与 Metal 4 MetalFX 变体观测探针（提交 cc649ea，shim/overrides/MetalFX.m）。ML/张量符号目前不在检测面内。
- MTLTensor、MTL4MachineLearning* 是 Metal 框架的系统符号（非私有）：链接它们的应用在 iPadOS 26/27 上由系统直接提供，兼容层默认无需翻译。GPTK 4 官方技能库的跨 API 对照表亦将 MTL4MachineLearningCommandEncoder 标为无 D3D12/Vulkan 对应（「N/A — CoreML inference in command buffers」），即移植语境下它是 Metal 独有面。来源：<https://github.com/apple/game-porting-toolkit>（Game Porting Toolkit 4 技能参考，Apache 2.0；translating-to-metal4-api 技能）。
- 资源面：.mtlpackage 只是应用包内普通文件，透传即可；无需兼容层改动（推测，基于其为普通库文件、经 newLibraryWithURL 加载的事实）。

## 6. 当前范围可行性评估

- **无具体 ML 用例**：调研范围内没有已确认使用 MTLTensor/ML 编码器的目标应用；macOS 应用更常见的系统级 ML 路径是 MetalFX（仓库已有探针覆盖）。因此「现在实现」没有需求驱动。
- **SDK 代际依赖**：开发侧需 Xcode 26/27 + macOS 26/27（转换与调试工具都在此侧）；运行侧需 iPadOS 26/27（符号可用性 26.0+/27.0+）。目标设备系统版本已满足。
- **工具链在 macOS 侧**：metal-package-builder（xcrun/Metal 工具链）、coremltools（Python）、Xcode/Instruments、ML Network Debugger 均为 macOS 侧；iPad 端无对应 CLI。任何 ML 资产重打包都必须在 Mac 构建机完成（与现有转换流程同侧，无新增宿主需求）。
- **目标硬件（M5 类 = Apple10）**：Metal 4 全量（Apple7 基线）+ 神经加速器（Apple10）均在覆盖内；若未来目标下探到 M1/M2 代设备，ML 编码与张量仍可用（Apple7/8），但无神经加速器硬件路径（TensorOps 仍按软件路径运行——Apple 未公布无加速器时的性能数字，标注为未找到）。
- **运行模型**：ML 编码器把整网放进 GPU 时间线，与渲染/计算同缓冲区同步（MTLStageMachineLearning），官方定位是「通常比从 CPU 跑模型再把结果交给 Metal 工作负载更省时、开销更低」（示例指南 Overview 逐字）。对「移植后应用自带 ML 后处理」的场景，这是比经 CPU/Core ML 往返更同管线的路径——但前提是应用本身这么写，兼容层不改变这一点。

## 7. Go/No-Go 建议与触发条件

**建议：No-Go（主动实现），转为「检测 + 透传 + 文档」姿态；满足下列任一触发条件时升级为条件性 Go。**

触发条件（满足其一即重新评估）：
- T1：目标应用二进制引用 MTL4MachineLearning*、MTLTensor、MTLStageMachineLearning 等符号（用 nm/otool 对 Mach-O 检查；只读检查，不改代码）。
- T2：目标应用包内含 .mlpackage/.mtlpackage 资产，或转换流程需要重打包 ML 资产。
- T3：原生移植决策包含神经渲染后处理（色调映射、去噪、神经材质/几何压缩等），需要评估 ML 编码器 vs MPS Graph vs MetalFX 三条路径。
- T4：本项目自有工具链（如画质后处理）考虑引入 ML 推理。

触发后的行动清单（按序）：
1. 在 Metal 4 检测矩阵中加入张量/ML 符号的运行时探测（沿用现有观测式探针模式）。
2. macOS 构建侧建立离线转换 SOP：coremltools（mlprogram）→ xcrun metal-package-builder -ml → .mtlpackage 入包。
3. 用 Apple 官方示例（Xcode 内置：GPU timeline ML 模型示例、inline ML operations 示例、irradiance 训练示例）在目标 iPad（iPadOS 26+/27，M5 类）做端到端冒烟：加载→编译管线状态→dispatch→barrier 同步→读回。
4. 若用到量化/scale plane：确认运行系统 ≥ macOS/iOS 27 且设备为 Apple10+，否则回退非量化路径。

前置条件（若投入）：macOS 26/27 构建机 + Xcode 26/27；Python coremltools；iPadOS 26/27 测试设备；M5/A19 类设备（神经加速器验证）；Apple 官方示例代码（随 Xcode 分发，公开）。

## 8. 未验证 / 推测 / 缺口

- **量化类型的逐 case 可用性未逐项核对**：MTLTensorDataType 页面头部标 26.0+ 并列出全部 case（含 4/8 位浮点、2 位整数、UE8M0），但「哪些 case 从 26.x/27 起」的逐 case 可用性标注未在本次抓取文本中确认；WWDC26 330 讲解口径为 4/8 位整数随 26 更新、4/8 位浮点与 2 位整数/E8M0 为 27 新增（转述，未逐字核对音频）。实现前应以目标 SDK 头文件为准。
- **metal-package-builder 无公开独立仓库**：GitHub 检索未找到 Apple 官方仓库（标注为未找到）；其随 Metal 工具链分发（xcrun 可定位）由官方指南命令与论坛帖佐证。
- **MTL4MachineLearningPipelineReflection 仅确认 bindings 成员**；是否还有其他成员未确认。
- **无公开性能基准**：Apple 未发布 ML 编码器/TensorOps 在 iPad M5 上的性能数字；本次检索也未找到受控对照。神经加速器的收益口径只有 Apple 会话的定性描述。标注为未找到。
- **Feature Set Tables 脚注疑似排版问题**：提取文本中脚注称「the Metal 4 programming model is available as of Apple9」，与同表特性行（Apple7）及 WWDC25 的 M1/A14 口径冲突，疑为 PDF 文本提取伪影；以特性行与运行时 supportsFamily: 查询为准。
- **MTLPackage 加载的 URL 形式**：论坛帖 806361 提示需 file:/// 形式 URL（开发者回答口径）；官方指南未给出加载代码，WWDC25 262 给出 newLibraryWithURL 调用。
- **M6/Apple11**：Feature Set Tables 已列出 M6 系列 = Apple11（Metal 3 & 4），但 Apple11 的 ML 增量无任何文档/会话说明（标注为未找到）。

## 9. 来源清单

Apple 官方文档（符号与指南，2027-01-01 抓取）：
1. MTLTensor — <https://developer.apple.com/documentation/metal/mtltensor>
2. MTLTensorDescriptor — <https://developer.apple.com/documentation/metal/mtltensordescriptor>
3. MTLTensorDataType — <https://developer.apple.com/documentation/metal/mtltensordatatype>
4. MTLTensorUsage — <https://developer.apple.com/documentation/metal/mtltensorusage>
5. MTLTensorBinding — <https://developer.apple.com/documentation/metal/mtltensorbinding>
6. MTLTensorAuxiliaryPlaneDescriptor — <https://developer.apple.com/documentation/metal/mtltensorauxiliaryplanedescriptor>
7. MTLTensorPlaneType — <https://developer.apple.com/documentation/metal/mtltensorplanetype>
8. MTLDevice（makeTensor/tensorSizeAndAlign）— <https://developer.apple.com/documentation/metal/mtldevice>
9. MTLBuffer（makeTensor）— <https://developer.apple.com/documentation/metal/mtlbuffer>
10. MTL4MachineLearningCommandEncoder — <https://developer.apple.com/documentation/metal/mtl4machinelearningcommandencoder>
11. MTL4MachineLearningPipelineDescriptor — <https://developer.apple.com/documentation/metal/mtl4machinelearningpipelinedescriptor>
12. MTL4MachineLearningPipelineState — <https://developer.apple.com/documentation/metal/mtl4machinelearningpipelinestate>
13. MTL4MachineLearningPipelineReflection — <https://developer.apple.com/documentation/metal/mtl4machinelearningpipelinereflection>
14. MTL4CommandBuffer（makeMachineLearningCommandEncoder）— <https://developer.apple.com/documentation/metal/mtl4commandbuffer/makeMachineLearningCommandEncoder()>
15. MTL4Compiler — <https://developer.apple.com/documentation/metal/mtl4compiler>
16. MTLStages / MTLStageMachineLearning — <https://developer.apple.com/documentation/metal/mtlstages> 、<https://developer.apple.com/documentation/metal/mtlstages/machinelearning>
17. MTL4PipelineOptions / MTL4ShaderReflection — <https://developer.apple.com/documentation/metal/mtl4pipelineoptions> 、<https://developer.apple.com/documentation/metal/mtl4shaderreflection/bindinginfo>
18. MTLBindingType.tensor — <https://developer.apple.com/documentation/metal/mtlbindingtype/tensor>
19. MTLGPUFamily.apple10 / .metal4 / .apple11 — <https://developer.apple.com/documentation/metal/mtlgpufamily/apple10> 等
20. 示例指南：Running a machine learning model on the GPU timeline — <https://developer.apple.com/documentation/metal/running-a-machine-learning-model-on-the-gpu-timeline>
21. 示例指南：Running inline ML operations in a shader with Metal 4 — <https://developer.apple.com/documentation/metal/running-inline-ml-operations-in-a-shader-with-metal-4>

WWDC 官方会话页：
22. WWDC25 Session 262「Combine Metal 4 machine learning and graphics」— <https://developer.apple.com/videos/play/wwdc2025/262/>
23. WWDC26 Session 330「Optimize custom machine learning operations with Metal tensors」— <https://developer.apple.com/videos/play/wwdc2026/330/>
24. WWDC26 Session 359「Build real-time neural rendering pipelines with Metal」— <https://developer.apple.com/videos/play/wwdc2026/359/>
25. WWDC26 Metal guide「What's new in Metal」— <https://developer.apple.com/wwdc26/guides/metal>

其他一手来源：
26. Metal Feature Set Tables（PDF，2026-10-23 版）— <https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf>
27. Metal Shading Language Specification（§7.2 张量操作）— <https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf>
28. Apple Game Porting Toolkit（GPTK 4 技能参考仓库，Apache 2.0）— <https://github.com/apple/game-porting-toolkit>
29. Apple 开发者论坛（.mtlpackage 加载与 metal-package-builder 定位）— <https://developer.apple.com/forums/thread/806361> 、<https://developer.apple.com/forums/tags/compiler>

——
本笔记为 wayfinder 研究票 #36 产出；公开内容边界：不含具体应用/游戏名、发行商、商店名、私有路径或本地实测数据。