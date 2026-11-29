# 《Whiplash》第一轮测试口径

- 使用用户指定的 `/Users/teeate/Desktop/aespa - Whiplash.mp4`。SHA-256 为 `6052dad937731085054da752598244a922d369634ef4ff58017d1e570013c440`，文件 1,211,147,800 字节，时长 190.541667 秒。H.264 4096×2304、24 fps、8-bit BT.709，AAC 48 kHz 双声道，无字幕轨。
- 使用当前工作树（基于 `fb7eac5b946ca9ac815899822253cb491a2544cd`，包含已有未提交修改）独立构建 arm64 Release。测试程序 SHA-256 为 `a87eb2cd4c37a275f8cf5065c8b929b5183e98d55cb449b1d03c08f71d19976c`，深度签名验证通过。macOS 27.2.1（26B131），Apple M1 Pro（8 核 CPU、16 GB 统一内存），接入交流电。测试工程采用独立 bundle ID `com.macrifeplayer.benchmark.round1`，启动参数覆盖续播记录为空，直接打开原文件。
- 每次以真实播放器窗口播放，开启 Tab 统计，音量参数为 0，音频解码和音频主时钟照常工作。使用 VideoToolbox 硬解、原尺寸输出，关闭 MetalFX 空间超分及 Anime4K。插帧组选择 Core ML RIFE 4.26、720p 光流（模型 1280×768）、3 实例。预热前已存在本机解包模型缓存。每轮重启进程，不清系统文件或模型缓存。
- 原速、2×、目标 60 各三轮，按 off/x2/fps60、fps60/off/x2、x2/fps60/off 轮换顺序。每组后跟一次 2× 关闭逐帧追踪的对照，CPU、内存和 Tab 均照常采样。每次 32 秒触发面板快照，约 0.8 秒后退出。稳态取源片 PTS [3, 15) 秒，同一区间的实际墙钟耗时包含回填。另有一次 12 秒的试跑。
- 热模型组在同一进程已开始播放后发起一次回片头请求（目标 0.001 秒）。连续跳转组使用播放器现有 `MP_SEEK_LOOP=6.5`，每次进程运行 55 秒，用相同算法覆盖多组向前和向后跳转；这测量提交 seek 请求以后的耗时，不含人手拖动或 AppKit 处理鼠标事件的时间。
- `MP_FILE_TRACE=<绝对路径>` 开启有界内存事件记录，正常退出时写 JSON。事件使用 Core Animation 单调时钟，呈现使用 drawable 的 `presentedTime`。只将时间戳大于 0 的回调计为确认呈现。每个视频帧有选帧序号与来自成品队列的代际；各推理任务在同一代际内以作业序号配对，视频包按文件位置配对。原帧、插帧依据引擎输出标记。显示回调、渲染 GPU 时间与模型耗时可以分开检查。
- 音画偏差为提交时读取播放器已校准的音频主时钟，加上提交到系统呈现的时间差，再减视频 PTS。首个同步画面取第一张估计偏差在一个源帧以内的已呈现画面。这个读数用于应用内追踪。屏幕扫描、扬声器、蓝牙和实际声学延迟未测量。
- 帧间隔统计基于按时间排序的不同视频帧。超过对应 PTS 差理论允许的最长整刷新间隔再加半个刷新周期才计一次超期。刷新周期按窗口所在屏幕报告的最大刷新率估计，ProMotion 的每次实际刷新机会可能变化。另计媒体时间线上缺少的目标 tick，其中包含切镜保护、调度丢帧和系统未确认呈现等可能原因。
- 采样峰值内存取每 2 秒的进程 physical footprint，CPU 按 `getrusage` 差分，100% 相当于一个核心。渲染 GPU 时间仅覆盖窗口渲染 command buffer。各阶段可能并发，耗时不可直接相加。回填以成品缓冲状态机的 pause 到 play 事件计算；若退出时仍在回填，标记为 null。固定片段内的回填按与实测片段墙钟区间的交集统计。
- 原始数据按模式与运行序号命名；日志保留未采样对照和引擎诊断。运行 `python3 analyze.py` 可从同目录原始记录生成 `summary.json`。所有分位数采用最近秩，每轮先独立计算。

## 单轮复跑

将 `BENCH_APP` 指向独立偏好域的 Release 测试应用，在空目录执行下列命令。三种档位分别传 `off`、`x2`、`fps60`。本轮检测到的 drawable 尺寸为 2560×1440，屏幕上报最高 120 Hz，复跑时应核对两个值。需保持窗口可见。

```sh
MP_OPEN_FILE='/Users/teeate/Desktop/aespa - Whiplash.mp4' \
MP_FILE_TRACE="$PWD/x2-1.json" MP_DUMP_STATS=1 MP_DUMP_EXIT=1 \
MP_DUMP_DELAY=32 MP_CPUSEC=2 MP_MEMSEC=4 \
"$BENCH_APP/Contents/MacOS/Macrife Player" \
  -macrife.playbackProgress '{}' -macrife.rifeRateMode x2 \
  -macrife.interpolation.rife.v426.flowResolution p720 \
  -macrife.interpolationBackend rifeCoreML -macrife.rifeModel v426 \
  -macrife.metalFX off -macrife.anime4k off -macrife.volume 0 > x2-1.log 2>&1
```
