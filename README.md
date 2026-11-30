# Macrife Player 2.0

<p>
  <strong>专为 macOS / Apple Silicon 打造的下一代原生 GPU 实时 AI 补帧与画质增强播放器</strong>
</p>

<p>
  <img src="https://img.shields.io/badge/Platform-macOS%2015.0%2B-blue?logo=apple" alt="Platform · macOS 15.0+" />
  <img src="https://img.shields.io/badge/Architecture-Apple%20Silicon%20(arm64)-orange" alt="Architecture · Apple Silicon (arm64)" />
  <img src="https://img.shields.io/badge/Render-Metal%203%20%7C%20MetalFX-purple" alt="Render · Metal 3 | MetalFX" />
  <img src="https://img.shields.io/badge/AI%20Engine-RIFE%204.26%20%7C%20Apple-green" alt="AI Engine · RIFE 4.26 | Apple" />
  <br />
  <img src="https://img.shields.io/badge/Core-FFmpeg%20%7C%20VideoToolbox-red" alt="Core · FFmpeg | VideoToolbox" />
  <img src="https://img.shields.io/badge/Language-Swift%205.10%2B-FA7343?logo=swift" alt="Language · Swift 5.10+" />
  <img src="https://img.shields.io/badge/Version-2.0.0-informational" alt="Version · 2.0.0" />
</p>


Macrife Player 是面向 Apple Silicon 的原生 macOS 播放器，可播放本地视频，也可通过 UVC 采集卡查看游戏主机等 HDMI 设备的输出。底栏可独立开关实时补帧、MetalFX 空间超分辨率和 Anime4K。视频和采集卡各自保存补帧及画质设置。

## 开始使用

- **看本地视频**。把视频拖进窗口，或按 `⌘O` 打开文件。
- **看主机画面**。接入采集卡后，选择「文件 → 打开采集卡」，指定视频设备、格式和帧率。需要声音时可同时选择音频设备，并按系统提示授权。
- **调整补帧**。用底栏切换档位，或从「视频」和「采集卡」菜单打开对应的补帧设置，选择后端和目标帧率。

## 本地视频播放

- **媒体格式与解码**。播放 MP4、MKV、MOV、WebM 等常见容器。FFmpeg 负责解封装和软件解码，受支持的编码可走 VideoToolbox 硬解。解码方式可在视频设置中切换。
- **进度条预览**。白色进度随播放时间平滑推进。鼠标悬停时，缩略图会单独解码对应位置的原始视频帧，跳过补帧处理。点击或拖动进度条即可跳转。
- **播放列表与断点续播**。可一次打开多个文件，在播放列表中切换条目、拖动排序，也可以将列表保存为 JSON。再次打开看到一半的视频时，播放器可恢复上次的播放位置。
- **多音轨**。通过「音轨」菜单切换文件自带的不同语言或音频版本。

## 实时补帧

补帧根据相邻画面估计运动并生成中间帧。普通本地视频可以选 2× 至 5× 倍率、固定 60 或 120 FPS，或在详细设置里输入 24–240 FPS 的目标值。目标值用来安排输出节奏，实际帧率取决于源片、后端、硬件和显示器刷新率。

| 后端 | 工作方式与限制 |
| --- | --- |
| **RIFE 4.26（Core ML）** | 提供 RIFE 4.26 和 Heavy 两套 FP16 权重。可按权重选择光流分辨率，并调整镜头转场保护和静止画面跳过。 |
| **RifeMetal Fast** | 基于 RIFE 4.25 的 Metal 路径。运动估计可用较低分辨率，合成仍在源尺寸进行。支持 SDR 2×。 |
| **ODF-VFI** | 四阶段 Metal 路径，同样按源尺寸合成。可调整光流档位，在运算开销和运动细节之间取舍。支持 SDR 2×。 |
| **Apple 系统补帧（VideoToolbox）** | 使用 Apple 系统模型，支持 SDR 2×，需要 macOS 26 或更新版本。采集时按采集源尺寸处理，本地视频可选择推理尺寸。 |
| **VT 光流＋原尺寸合成** | 实验性后端。低分辨率用于估计双向运动，Metal 按源尺寸合成中间帧。支持 SDR 2×，需要 macOS 15.4 或更新版本。 |
| **MetalFX 补帧** | 实验性后端。支持 SDR 2×，需要 macOS 26 或更新版本及受支持的 GPU。 |

本地视频补帧还可以调整**预缓冲时长**和**帧缓存预算**。预缓冲让播放器提前算好一段中间帧，用于应付短暂的计算波动。实际能存多少帧取决于分辨率和内存预算。模型本身的内存另计。

## 采集卡与低延迟

- **输入与音频**。采集面板可选视频设备、采集格式、帧率和音频设备。YUVS／YUY2 这类未压缩输入可直接交给 Metal 显示。
- **主机 30 FPS 模式**。当游戏实际输出 30 FPS、采集卡以 60 FPS 送入重复帧时，选择「主机 30 FPS（补到 60 FPS）」。播放器隔帧取样，再生成中间帧。原生 60 FPS 游戏可选「原始输入」。
- **延迟策略**。「极限电竞」优先处理较新的输入帧，减少排队等待。「平衡抗抖动」保留少量缓冲，以吸收输入或推理耗时的波动。两种策略都可以开启补帧。
- **色彩匹配**。采集画面出现黑位发灰、暗部压黑或偏色时，可在采集卡设置中检查限制范围／全范围，以及 BT.601、BT.709、BT.2020 色度矩阵。

在 M1 Pro 与 USB3 Video 采集卡的 1080p YUVS 测试里，ODF-VFI 384p 将 30 FPS 内容补到 60 FPS，十分钟平均呈现 **59.92 FPS**，其中 **29.94 FPS** 为插帧。报告的延迟范围从采集回调时轴到 GPU 画面呈现，属于应用内测量。[查看测试条件与完整结果](output/capture-perf-20261129/RESULTS.md)

## 画质增强

- **MetalFX 空间超分辨率**。放大视频画面时使用空间上采样，适合低分辨率内容在高分辨率屏幕上播放。它与补帧后端中的「MetalFX 补帧」可分别设置。
- **Anime4K**。为动画画面提供线条恢复和降噪的画质预设，可按片源调整锐度和降噪强度。
- **HDR 转 SDR**。在 SDR 显示环境下将 HDR 亮度映射到可用范围，可选择自动、ACES、Hable、BT.2446a 或 Reinhard。
- **双场反交错**。播放 50i／60i 等隔行素材时，可选择自动识别或手动开启，将两个场转换成逐行画面，减轻运动边缘的梳齿。

## 字幕和同步

- **内嵌与外挂字幕**。在「字幕」菜单切换、添加或关闭字幕，也可将 ASS、SSA、SRT 或 WebVTT 文件拖进播放窗口。ASS／SSA 由 libass 渲染，内嵌的 PGS、VobSub 等位图字幕也可随视频显示。
- **字幕样式**。在 `⌘,` →「字幕」中预览并调整字体、大小、垂直位置、描边和阴影。样式设置主要作用于文本字幕，ASS 固定定位和部分特效沿用字幕文件的定义。
- **时间偏移**。字幕与对白对不上时，可调整显示时间。负值让字幕提前，正值让字幕延后，也可以一键归零。

## 性能监看

按 `Tab` 打开监看面板。可以查看输入分辨率和帧率、解码与渲染帧率、补帧目标、队列和缓冲情况，以及 CPU 和内存占用。采集时还可分开查看采集输入、输出呈现和插帧帧率。延迟 P50 是中位数，P95 反映较慢一批画面的等待情况。

## 快捷键

| 快捷键 | 操作 |
| --- | --- |
| `⌘O` | 打开视频 |
| `空格` | 播放或暂停 |
| `←` / `→` | 后退或前进 5 秒 |
| `⌘L` | 展开或收起播放列表 |
| `⌘,` | 打开设置 |
| `Tab` | 显示或隐藏性能监看 |
| `⌘W` | 关闭当前视频 |

## 系统要求

需要 Apple Silicon Mac 和 macOS 15.0 或更新版本。各补帧后端的额外要求见上表。

## 技术资料

- [本地视频播放优化](docs/VIDEO_PLAYBACK_OPTIMIZATION_PLAN.md)
- [采集卡延迟与补帧验证](docs/CAPTURE_LATENCY.md)
- [VT 光流与原尺寸合成](docs/VT_OPTICAL_FLOW.md)

开发者 TeeAte。[联系邮箱](mailto:Theate1423@gmail.com)

第三方组件沿用各自的许可证。
