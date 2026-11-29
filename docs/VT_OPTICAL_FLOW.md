# VT 光流与原尺寸合成

2026-11-22：新增独立后端 `vtOpticalFlow`，菜单名「VT 光流＋原尺寸合成（实验性）」。既有 Apple 低延迟补帧接口保持独立。

## 路线与边界

- macOS 15.4 以上，运行时检查 `VTOpticalFlowConfiguration.isSupported`；当前只接 SDR、8-bit NV12/YUVS、2X。失败继续进入现有 Core ML RIFE 回退。
- 默认 384p；192/256/320/384/480/576/720/1080/1440p 是**推理尺寸上限**，不改变输出尺寸。尺寸按画幅比例取偶数，状态显示实际尺寸。
- VT 使用 `.normal`、`.revision1`，系统管理模型与计算设备。没有 ANE 占用或全核心调度保证。
- 源 NV12 只做读取；YUVS 在 GPU 上转换成源尺寸 NV12 后参与合成。返回的原帧保留原始 pixel buffer，低尺寸 RGBAHalf 只供 VT 估计双向运动。
- Metal 在推理网格上执行四次固定点逆映射并估计双向一致性，再以 FP32 插值运动场；亮度、色度分别从两张原尺寸 YUV 图像取样融合，输出保留源色彩范围和元数据。没有文字检测、ROI 或源像素保护区，也没有低清中间帧放大。
- 这不是学习式遮挡/细节修复模型。遮挡、快速运动、低纹理与亚像素流误差仍可能产生重影或边缘闪动；源尺寸合成只消除了低清图像放大的原因，不能保证所有文字完全稳定。

## VT 光流映射

当前系统上，Revision 1 输出 `TwoComponent16Half`，缓冲区包含右侧/底部填充。实测输入平移 `(20,-12)` 像素时，正向流约 `(5,-3)`，反向流约 `(-5,3)`；454×256 和 1024×576 输入均如此。有效区域位于缓冲区左上角，宽高为推理尺寸的四分之一，流位移同样为四分之一输入像素单位。

因此合成器按**推理尺寸/4**定位流、将位移乘 4 后换算为源尺寸，不能把整个分配的 flow raster 当作覆盖画面的归一化纹理。该映射由当前 Revision 1 的本机测试确定，并非苹果文档明确承诺的跨版本格式契约。后续系统升级需重跑方向/填充测试。

## 调度

每个视频/采集管线各自持有 VT 模型、图像历史、失败状态、设置键和最近耗时窗口；切换后端、帧率、格式、分辨率、时间戳间断时丢弃历史。VT 的第一对或不连续提交使用 `.random`，连续帧对使用 `.sequential`。

输入缩小/转 RGB、VT 光流、源尺寸合成串入同一个 Metal command buffer，最后只等待一次；YUVS 预转换沿用现有转换器。复用双向流缓冲，保持现有采集有界队列与视频缓冲规则，不新增前瞻帧。

## 验证

```sh
sh Tests/run-vt-optical-flow-tests.sh output/capture-text-live-20261117/player-source
sh Tests/run-vt-optical-flow-tests.sh --replay-only output/capture-text-live-20261117/player-source
sh Tests/run-interpolation-settings-tests.sh
```

GPU/VT 测试须在允许 IOSurface、Metal 与系统模型服务的进程环境运行。

测试覆盖双向光流符号、XY 单位、填充映射、解析光流合成、零光流下全/限制范围亮度及色度逐像素一致、实际 VT 低档静态细节、运动中点、独立历史、时间戳间断、2X 限制、YUVS 原帧不变，以及 1440p/4K 输出几何。测试生成的 2K/4K 缓冲不能证明某张采集卡支持该输入模式。

保存的 16 张真实 1080p 采集帧用于回放，静态边缘 MAE 以相邻源帧均值为参考，只统计相邻亮度差≤2 且边缘对比≥24 的位置；不是感知质量分数，也不是中间帧真值。每对耗时包含输入准备/光流/原尺寸合成，排除模型创建与前几对预热，不能当作端到端延迟或稳定输出帧率。

本次原始日志、实际播放检查与最终数字见 `output/vt-optical-flow-20261122/validation.json`。

## 官方资料

- [VTOpticalFlowConfiguration](https://developer.apple.com/documentation/videotoolbox/vtopticalflowconfiguration)
- [VTOpticalFlowParameters](https://developer.apple.com/documentation/videotoolbox/vtopticalflowparameters)
- [VTFrameProcessor](https://developer.apple.com/documentation/videotoolbox/vtframeprocessor)
- [WWDC25 Session 300](https://developer.apple.com/videos/play/wwdc2025/300/)

## 2026-11-22 · 采集延迟优化

上一版在每个全尺寸亮度/色度像素重复计算四轮流反解与一致性，现改为在推理网格计算位移与融合权重，再插值运动场并从原图采样。中间缓存是 RGBA32Float 位移与 RG32Float 权重，不是低清图像。整体四轮反解、双向一致性与源尺寸 FP32 图像取样保留；零流下全/限制范围 luma/chroma 仍逐像素一致。

同一组输入依次执行前后两份实现，384p 暖机平均处理 20.737→17.181 ms，P95 25.257→18.712 ms；稳定边缘 MAE 1.3053→1.2969 /255。这是处理成本降低，不是端到端延迟测量。192/256/384 档在此系统上可能落在相同最小模型规格，192p 并不保证比 384p 更快。

全局采集显示端最多允许一张 GPU draw 在途，文件播放仍为三张；采集 drawable 仍为两个，保持同步显示。Tab「采集管线」新增从采集回调到处理开始的输入等待 P50/P95，用来定位主线程之外的输入积压。该等待也不含采集卡硬件、USB 和屏幕扫描。

验证日志见 `output/vt-optical-flow-latency-20261122/`。硬件现场帧率、操作跟手和面板等待数值仍需实际设备验证。
