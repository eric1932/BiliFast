# RateProbe：切换倍速时音画一起顿一下，是不是 AVPlayer 自己的问题

一个独立的小 iOS App，不依赖 Flutter、B 站网络和 BTR。播放器的写法照搬 BiliFast 的 `NativePlayer`（`ios/Runner/PlayerRegistry.swift`），测试片的结构照搬 B 站：fMP4 字节范围 HLS、独立的音频轨、5 秒一个关键帧（`PlaylistBuilder`）。测试片由 App 内 127.0.0.1 上的服务器提供，和 BTR 一样。App 会自动切换倍速，用数字量出每次切换停了多久。

## 怎么量

AVPlayer 的画面和声音都跟着 `AVPlayerItem.timebase` 这个时钟走。App 记录三样东西：

- 一个独立线程每 2ms 读一次这个时钟。不在主线程上读，主线程被占住时也照样采得到。
- 主线程每次屏幕刷新时，从 `AVPlayerItemVideoOutput` 记录新帧出现的时间。
- AVFoundation 的每个事件，都打上 host time（`CACurrentMediaTime`）。

每次切换后取 1.5 秒窗口，算出：

| 列 | 含义 |
|---|---|
| `tbStop` | 按 timebase 自己的通知算：速率被设成 0 到被设成新速率之间隔了多久（不依赖采样） |
| `freeze` | 按采样算：时钟完全不走的最长一段 |
| `lost` | 和"瞬间切到新倍速"相比，播放进度落后了多少墙钟时间 |
| `skip` / `back` | 停完以后时钟往前跳 / 往回跳了多少媒体时间 |
| `frameGap` | 两个新画面帧之间最长的间隔。它经 `itemTime(forHostTime:)` 换算，跟的是同一个时钟，不是独立测量；主线程忙时它也会变长 |
| `settle` | 多久之后进度稳定按新倍速走 |
| `tb` | timebase 速率的变化序列，`1>0>2` 表示中途被设成 0 |
| `io` | 切换那一刻 AVAudioSession 的 IO 缓冲 |
| `ctrl…` | 同样的指标在切换前 1.5 秒里的值，作为噪声底 |

时钟只能说明播放器内部停了多久。用户实际听到、看到的，要靠录屏或录像来核对。

## 试验（每组只比基准 `base` 改一处）

`base` 照 BiliFast 的写法：AVPlayerLayer + 画中画、VideoOutput、`MPNowPlayingSession`，每次改速率都写一次锁屏信息；切换位置在每个 GOP 里随机取。

- 播放器写法：`noOutput`（不挂 VideoOutput）· `noPiP` · `noNowPlaying` · `noDefault`（不写 defaultRate）· `rate`（用 `player.rate =` 代替 `playImmediately`）· `avkit`（换成 AVPlayerViewController 渲染，倍速仍由我们的代码设）
- 音频：`varispeed` / `timeDomain` / `spectral`（`audioTimePitchAlgorithm`）· `muted` · `videoOnly`（HLS 去掉音频轨）· `a44k`（AAC 44.1kHz）
- 片源：`mp4`（本地合流 MP4，非 HLS）· `hevc`
- 切换方式：`afterKey` / `beforeKey`（关键帧后 0.1 秒 / 下一个关键帧前 0.5 秒）· `from125`（1.25↔2）
- 诊断用：`noWait`（关掉 automaticallyWaitsToMinimizeStalling，等可以流畅播放再开始）· `base2`（最后再跑一次基准，看有没有漂移）

默认不跑、要用 `RP_TRIALS` 点名的：
- `busy30` / `busy100`：切完速率后把主线程占住 30 / 100ms，模拟 Flutter 在主线程上建一帧，看主线程忙会不会把停顿拉长。
- `io5` / `io10`：用 `AVAudioSession.setPreferredIOBufferDuration` 把 IO 缓冲设成 5 / 10ms。

## 用法

```bash
tools/rate_probe/make_media.sh          # 生成测试片（需要 ffmpeg，约 65 MB，不进 git）
tools/rate_probe/run.sh sim             # 已启动的模拟器：只验证流程，数字不算
TEAM=<开发团队 ID> tools/rate_probe/run.sh phone <UDID>   # 真机，全部跑完约 12 分钟，手机保持解锁
```

环境变量：`RP_TRIALS=base,videoOnly`（只跑这几组）、`RP_CYCLES=3`（每组切几个来回）、`RP_ROUNDS=1`、`RP_MODE=manual RP_SOURCE=hls|mp4`（系统播放器，用它自带的 ⋯ → 播放速度菜单手动切，每次切换也照样测）。

不带环境变量、直接在手机上点开 App，会出现三个按钮：自动 A/B，以及两种系统播放器手动模式。

测到的结论见 `findings.md`。

输出同时写到终端和 App 的 Documents（在"文件"App → 我的 iPhone → RateProbe 里能找到）：`rateprobe-<时间>.log` 保存全部输出，`.jsonl` 每次切换一行，附完整事件时间线。
