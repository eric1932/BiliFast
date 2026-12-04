import AVFoundation
import AVKit
import CoreMedia
import MediaPlayer
import UIKit

enum Source: String { case hls, hlsVideoOnly, mp4 }
enum Renderer: String { case layer, avkit }
/// How a rate is set. `bf` is BiliFast's NativePlayer.setRate (PlayerRegistry.swift, 1.5.0).
enum Method: String { case bf, noDefault, rate }
/// Where in the GOP a switch lands: anywhere (a new draw for every switch), just past a keyframe, or half a second
/// before the next one.
enum Phase: String { case random, afterKeyframe, beforeKeyframe }

/// One playback setup. `base` copies BiliFast's iOS player: AVPlayerLayer with picture in picture attached, an
/// AVPlayerItemVideoOutput, an MPNowPlayingSession published to on every rate and status change, a 30 s forward
/// buffer, waiting to minimize stalls, local byte-range HLS with separate audio. Every other trial changes one thing.
struct Trial {
  var name: String
  var source = Source.hls
  /// The Media folder: h264, hevc, or h264-44k (the same picture, its AAC at 44.1 kHz).
  var codec = "h264"
  var renderer = Renderer.layer
  var pip = true
  var videoOutput = true
  var nowPlaying = true
  var muted = false
  var method = Method.bf
  var pitch: AVAudioTimePitchAlgorithm?
  var phase = Phase.random
  var waits = true
  var base: Float = 1
  var fast: Float = 2
  /// The main thread is kept busy this long right after the rate call, as a Flutter frame on the merged
  /// platform/UI thread would keep it.
  var busyMs = 0.0
  /// AVAudioSession's preferred IO buffer for this trial, ms; 0 leaves the session as it is.
  var ioBufferMs = 0.0

  static func make(_ name: String, _ change: (inout Trial) -> Void = { _ in }) -> Trial {
    var trial = Trial(name: name)
    change(&trial)
    return trial
  }

  static let all: [Trial] = [
    make("base"),
    make("noOutput") { $0.videoOutput = false },
    make("noDefault") { $0.method = .noDefault },
    make("rate") { $0.method = .rate },
    make("varispeed") { $0.pitch = .varispeed },
    make("timeDomain") { $0.pitch = .timeDomain },
    make("spectral") { $0.pitch = .spectral },
    make("afterKey") { $0.phase = .afterKeyframe },
    make("beforeKey") { $0.phase = .beforeKeyframe },
    make("from125") { $0.base = 1.25 },
    make("mp4") { $0.source = .mp4 },
    make("videoOnly") { $0.source = .hlsVideoOnly },
    make("muted") { $0.muted = true },
    make("a44k") { $0.codec = "h264-44k" },
    make("hevc") { $0.codec = "hevc" },
    make("noPiP") { $0.pip = false },
    make("noNowPlaying") { $0.nowPlaying = false },
    make("avkit") { $0.renderer = .avkit },
    make("noWait") { $0.waits = false },
    make("base2"),
  ]

  /// Not in the default run: RP_TRIALS names them.
  static let extra: [Trial] = [
    make("busy30") { $0.busyMs = 30 },
    make("busy100") { $0.busyMs = 100 },
    make("io5") { $0.ioBufferMs = 5 },
    make("io10") { $0.ioBufferMs = 10 },
  ]

  static func named(_ name: String) -> Trial? {
    (all + extra).first { $0.name == name }
  }

  var summary: String {
    "\(source.rawValue) \(codec) \(renderer.rawValue) pip=\(pip) output=\(videoOutput) nowPlaying=\(nowPlaying) "
      + "muted=\(muted) \(method.rawValue) pitch=\(pitch?.rawValue ?? "default") \(phase.rawValue) waits=\(waits) "
      + "\(num(Double(base)))<>\(num(Double(fast))) busy=\(Int(busyMs))ms "
      + "io=\(ioBufferMs > 0 ? "\(Int(ioBufferMs))ms" : "default")"
  }

  /// The keyframe times make_media.sh wrote with ffprobe for this trial's media.
  var keyframeFile: String {
    "Media/\(codec)/keyframes_\(source == .mp4 ? "mp4" : "hls").txt"
  }
}

struct Sample {
  let host: Double
  let media: Double
}

struct Event {
  let host: Double
  let text: String
}

struct Change {
  let host: Double
  let from: Float
  let to: Float
  let media: Double
  let callMs: Double
  let dropped: Int?
  let ioBufferMs: Double
}

final class VideoView: UIView {
  override class var layerClass: AnyClass { AVPlayerLayer.self }
  var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// Reads the item's timebase every 2 ms on a thread of its own, so a busy main thread hides nothing from it.
final class TimebaseSampler: @unchecked Sendable {
  private let lock = NSLock()
  private var buffer: [Sample] = []
  private var timebase: CMTimebase?
  private var running = false

  func start(_ timebase: CMTimebase) {
    lock.lock()
    self.timebase = timebase
    let started = running
    running = true
    lock.unlock()
    guard !started else { return }
    let thread = Thread { [weak self] in
      while let self, self.step() { usleep(2000) }
    }
    thread.qualityOfService = .userInteractive
    thread.start()
  }

  func stop() {
    lock.lock()
    running = false
    lock.unlock()
  }

  var samples: [Sample] {
    lock.lock()
    defer { lock.unlock() }
    return buffer
  }

  private func step() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard running, let timebase else { return false }
    let host = CACurrentMediaTime()
    let media = CMTimebaseGetTime(timebase).seconds
    if media.isFinite { buffer.append(Sample(host: host, media: media)) }
    return true
  }
}

/// Plays one trial and records, against host time (CACurrentMediaTime): the item's timebase every 2 ms
/// (TimebaseSampler), when the video output has a new frame (main thread, every display frame), and everything
/// AVFoundation reports. Automatic runs switch the rate at a point of the GOP the trial's phase picks; manual runs
/// only watch the rate the system player's menu sets.
@MainActor
final class TrialRun {
  static let warmup = 8.0
  static let gop = 5.0
  static let timeout = 150.0

  let trial: Trial
  let cycles: Int
  let manual: Bool
  let player = AVPlayer()
  let item: AVPlayerItem
  /// From make_media.sh's ffprobe; a 5 s grid from 0 if the file is missing.
  let keyframes: [Double]
  private let output: AVPlayerItemVideoOutput?
  private let sampler = TimebaseSampler()
  private var videoView: VideoView?
  private var pipController: AVPictureInPictureController?
  private var controller: AVPlayerViewController?
  private var nowPlaying: MPNowPlayingSession?
  private var observations: [NSKeyValueObservation] = []
  private var tokens: [NSObjectProtocol] = []
  private var timebase: CMTimebase?
  private(set) var frames: [Double] = []
  private(set) var events: [Event] = []
  private(set) var changes: [Change] = []
  private var current: Float
  private var lastPlayingRate: Float
  private var restoreIOBuffer: TimeInterval?
  private var startedPlaying = false
  private var nextAt: Double?
  private var doneAt: Double?
  let begun = CACurrentMediaTime()
  var onFinish: ((String?) -> Void)?
  var onManualChange: ((Change) -> Void)?

  var hasOutput: Bool { output != nil }
  var samples: [Sample] { sampler.samples }

  init(trial: Trial, url: URL, cycles: Int, manual: Bool = false) {
    self.trial = trial
    self.cycles = cycles
    self.manual = manual
    current = trial.base
    lastPlayingRate = trial.base
    let file = Bundle.main.resourceURL!.appendingPathComponent(trial.keyframeFile)
    let listed = ((try? String(contentsOf: file, encoding: .utf8)) ?? "")
      .split(whereSeparator: \.isNewline).compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.sorted()
    keyframes = listed.isEmpty ? stride(from: 0.0, to: 600, by: Self.gop).map { $0 } : listed
    item = AVPlayerItem(asset: AVURLAsset(url: url))
    item.preferredForwardBufferDuration = 30
    if let pitch = trial.pitch { item.audioTimePitchAlgorithm = pitch }
    if trial.videoOutput {
      let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
      item.add(output)
      self.output = output
    } else {
      output = nil
    }
    player.automaticallyWaitsToMinimizeStalling = trial.waits
    player.isMuted = trial.muted
  }

  func start(in box: UIView, parent: UIViewController) {
    switch trial.renderer {
    case .layer:
      let view = VideoView(frame: box.bounds)
      view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      view.backgroundColor = .black
      view.playerLayer.videoGravity = .resizeAspect
      view.playerLayer.player = player
      box.addSubview(view)
      videoView = view
      if trial.pip, AVPictureInPictureController.isPictureInPictureSupported() {
        let pip = AVPictureInPictureController(playerLayer: view.playerLayer)
        pip?.canStartPictureInPictureAutomaticallyFromInline = true
        pipController = pip
      }
    case .avkit:
      let controller = AVPlayerViewController()
      controller.player = player
      // The session below publishes, as in BiliFast; AVKit's own publishing would fight it.
      controller.updatesNowPlayingInfoCenter = !trial.nowPlaying
      parent.addChild(controller)
      controller.view.frame = box.bounds
      controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      box.addSubview(controller.view)
      controller.didMove(toParent: parent)
      self.controller = controller
    }
    if trial.ioBufferMs > 0 {
      let session = AVAudioSession.sharedInstance()
      restoreIOBuffer = session.ioBufferDuration
      try? session.setPreferredIOBufferDuration(trial.ioBufferMs / 1000)
      try? session.setActive(true)
    }
    if trial.nowPlaying {
      // BiliFast's NowPlaying.Session: one session for the player, everything published by hand.
      let session = MPNowPlayingSession(players: [player])
      session.becomeActiveIfPossible { _ in }
      nowPlaying = session
    }
    observe()
    player.replaceCurrentItem(with: item)
    player.defaultRate = trial.base
    // Not waiting to minimize stalls, a play before the item is ready stalls and stays stopped: tick starts it.
    if trial.waits {
      player.play()
      startedPlaying = true
      record(CACurrentMediaTime(), "play at \(num(Double(trial.base)))")
    }
  }

  func tearDown() {
    sampler.stop()
    observations.forEach { $0.invalidate() }
    observations = []
    tokens.forEach { NotificationCenter.default.removeObserver($0) }
    tokens = []
    player.pause()
    player.replaceCurrentItem(with: nil)
    pipController = nil
    // As BiliFast's NowPlaying.Session.end: no removePlayer, which removes KVO observers MediaPlayer may not have added
    // and throws; the session lets the player go when it is released.
    nowPlaying?.nowPlayingInfoCenter.nowPlayingInfo = nil
    nowPlaying = nil
    if let restoreIOBuffer { try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(restoreIOBuffer) }
    videoView?.playerLayer.player = nil
    videoView?.removeFromSuperview()
    videoView = nil
    if let controller {
      controller.willMove(toParent: nil)
      controller.view.removeFromSuperview()
      controller.removeFromParent()
      controller.player = nil
    }
    controller = nil
  }

  func tick(_ host: Double) {
    if !manual, host - begun > Self.timeout {
      finish("timeout after \(Int(Self.timeout)) s with \(changes.count) switches")
      return
    }
    guard item.status == .readyToPlay else { return }
    if !startedPlaying, item.isPlaybackLikelyToKeepUp {
      startedPlaying = true
      player.playImmediately(atRate: trial.base)
      record(host, "play at \(num(Double(trial.base))) once likely to keep up")
    }
    attachTimebase()
    guard let timebase else { return }
    let media = CMTimebaseGetTime(timebase).seconds
    guard media.isFinite else { return }
    if let output {
      let itemTime = output.itemTime(forHostTime: host)
      if output.hasNewPixelBuffer(forItemTime: itemTime),
         output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) != nil {
        frames.append(host)
      }
    }
    guard !manual else { return }
    if let doneAt {
      if host >= doneAt { finish(nil) }
      return
    }
    if nextAt == nil {
      guard player.timeControlStatus == .playing, media >= Self.warmup else { return }
      nextAt = phasePoint(after: media + 0.2)
    }
    if let nextAt, media >= nextAt { perform(media) }
  }

  /// Dropped video frames so far, by the access log; nil where there is none (a file).
  func droppedFrames() -> Int? {
    guard let events = item.accessLog()?.events, !events.isEmpty else { return nil }
    return events.reduce(0) { $0 + max(0, $1.numberOfDroppedVideoFrames) }
  }

  /// Seconds since the last keyframe at or before `media`.
  func gopPosition(of media: Double) -> Double {
    guard media.isFinite, let last = keyframes.last(where: { $0 <= media + 0.0005 }) else { return .nan }
    return media - last
  }

  /// The events of the last `seconds`, as ms since the trial began.
  func recentEvents(_ seconds: Double) -> String {
    let now = CACurrentMediaTime()
    return events.filter { $0.host >= now - seconds }
      .map { "\(Int((($0.host - begun) * 1000).rounded()))ms \($0.text)" }.joined(separator: " | ")
  }

  /// The first switch point at or after `media` that the trial's phase allows.
  private func phasePoint(after media: Double) -> Double {
    for (index, keyframe) in keyframes.enumerated() {
      let next = index + 1 < keyframes.count ? keyframes[index + 1] : keyframe + Self.gop
      let point: Double
      switch trial.phase {
      case .afterKeyframe: point = keyframe + 0.1
      case .beforeKeyframe: point = next - 0.5
      case .random: point = keyframe + Double.random(in: 0.1...max(0.1, next - keyframe - 0.3))
      }
      if point >= media { return point }
    }
    return .infinity
  }

  private func perform(_ media: Double) {
    let from = current
    let to = current == trial.base ? trial.fast : trial.base
    let dropped = droppedFrames()
    let io = AVAudioSession.sharedInstance().ioBufferDuration * 1000
    let start = CACurrentMediaTime()
    apply(to)
    let callMs = (CACurrentMediaTime() - start) * 1000
    if trial.busyMs > 0 {
      let until = CACurrentMediaTime() + trial.busyMs / 1000
      while CACurrentMediaTime() < until {}
    }
    current = to
    record(start, "switch \(num(Double(from)))>\(num(Double(to)))")
    changes.append(Change(host: start, from: from, to: to, media: media, callMs: callMs, dropped: dropped,
                          ioBufferMs: io))
    if changes.count >= cycles * 2 {
      nextAt = .infinity
      doneAt = start + Analysis.window + 0.3
    } else {
      // Past this switch's window in wall time, even at the faster rate.
      nextAt = phasePoint(after: media + Double(to) * (Analysis.window + 0.3))
    }
  }

  private func apply(_ value: Float) {
    switch trial.method {
    case .bf:
      player.defaultRate = value
      if player.timeControlStatus == .playing {
        player.playImmediately(atRate: value)
      } else if player.rate > 0 {
        player.rate = value
      }
    case .noDefault:
      if player.timeControlStatus == .playing {
        player.playImmediately(atRate: value)
      } else if player.rate > 0 {
        player.rate = value
      }
    case .rate:
      player.defaultRate = value
      player.rate = value
    }
  }

  private func finish(_ error: String?) {
    guard let onFinish else { return }
    self.onFinish = nil
    onFinish(error)
  }

  private func record(_ host: Double, _ text: String) {
    events.append(Event(host: host, text: text))
  }

  /// What BiliFast's NowPlaying.Session.refreshPlayback writes on every rate and status change.
  private func publishNowPlaying() {
    guard let nowPlaying, let item = player.currentItem else { return }
    let duration = item.duration.seconds
    nowPlaying.nowPlayingInfoCenter.nowPlayingInfo = [
      MPMediaItemPropertyTitle: "RateProbe \(trial.name)",
      MPMediaItemPropertyPlaybackDuration: duration.isFinite ? duration : 0,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: item.currentTime().seconds,
      MPNowPlayingInfoPropertyPlaybackRate: player.rate,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: player.defaultRate,
    ]
  }

  private func statusChanged(_ host: Double, _ text: String) {
    record(host, text)
    publishNowPlaying()
  }

  private func rateChanged(_ host: Double, _ rate: Float) {
    record(host, "rate=\(num(Double(rate)))")
    publishNowPlaying()
    guard manual else { return }
    if rate > 0, rate != lastPlayingRate {
      let media = timebase.map { CMTimebaseGetTime($0).seconds } ?? .nan
      let change = Change(host: host, from: lastPlayingRate, to: rate, media: media, callMs: 0,
                          dropped: droppedFrames(), ioBufferMs: AVAudioSession.sharedInstance().ioBufferDuration * 1000)
      changes.append(change)
      onManualChange?(change)
    }
    if rate > 0 { lastPlayingRate = rate }
  }

  private func observe() {
    observations = [
      player.observe(\.timeControlStatus, options: [.new]) { @Sendable [weak self] player, _ in
        guard let self else { return }
        let host = CACurrentMediaTime()
        let status = player.timeControlStatus
        let reason = player.reasonForWaitingToPlay?.rawValue
        let name = status == .playing ? "playing" : status == .paused ? "paused" : "waiting"
        onMain { self.statusChanged(host, "tcs=\(name)" + (reason.map { "(\($0))" } ?? "")) }
      },
      player.observe(\.reasonForWaitingToPlay, options: [.new]) { @Sendable [weak self] player, _ in
        guard let self else { return }
        let host = CACurrentMediaTime()
        let reason = player.reasonForWaitingToPlay?.rawValue ?? "nil"
        onMain { self.record(host, "reason=\(reason)") }
      },
      player.observe(\.rate, options: [.new]) { @Sendable [weak self] _, change in
        guard let self else { return }
        let host = CACurrentMediaTime()
        let rate = change.newValue ?? 0
        onMain { self.rateChanged(host, rate) }
      },
      item.observe(\.status, options: [.new]) { @Sendable [weak self] item, _ in
        guard let self else { return }
        let host = CACurrentMediaTime()
        let text: String
        switch item.status {
        case .readyToPlay: text = "item ready"
        case .failed: text = "item failed \(item.error.map { "\($0)" } ?? "")"
        default: text = "item unknown"
        }
        onMain { self.record(host, text) }
      },
    ]
    let center = NotificationCenter.default
    tokens = [
      center.addObserver(forName: AVPlayer.rateDidChangeNotification, object: player, queue: nil) { @Sendable [weak self] note in
        guard let self else { return }
        let host = CACurrentMediaTime()
        let reason = note.userInfo?[AVPlayer.rateDidChangeReasonKey].map { "\($0)" } ?? "?"
        onMain { self.record(host, "rateDidChange \(reason)") }
      },
      center.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: nil) { @Sendable [weak self] _ in
        guard let self else { return }
        let host = CACurrentMediaTime()
        onMain { self.record(host, "stalled") }
      },
      center.addObserver(forName: AVPlayerItem.newErrorLogEntryNotification, object: item, queue: nil) { @Sendable [weak self] note in
        guard let self else { return }
        let host = CACurrentMediaTime()
        let entry = (note.object as? AVPlayerItem)?.errorLog()?.events.last
        let text = "error log \(entry?.errorStatusCode ?? 0) \(entry?.errorComment ?? "")"
        onMain { self.record(host, text) }
      },
    ]
  }

  /// The item's timebase exists once it is ready to play. Its notifications are stamped on the thread that posts
  /// them; " main" marks those posted on the main thread, whose stamps a busy main thread delays.
  private func attachTimebase() {
    guard let timebase = item.timebase, timebase !== self.timebase else { return }
    if self.timebase != nil { record(CACurrentMediaTime(), "timebase replaced") }
    self.timebase = timebase
    sampler.start(timebase)
    let center = NotificationCenter.default
    tokens.append(center.addObserver(forName: CMTimebase.effectiveRateChanged, object: timebase, queue: nil) { @Sendable [weak self] _ in
      guard let self else { return }
      let host = CACurrentMediaTime()
      let rate = CMTimebaseGetRate(timebase)
      let effective = CMTimebaseGetEffectiveRate(timebase)
      let text = "tb rate=\(num(rate))" + (abs(effective - rate) > 0.001 ? " eff=\(num(effective))" : "")
        + (Thread.isMainThread ? " main" : "")
      onMain { self.record(host, text) }
    })
    tokens.append(center.addObserver(forName: CMTimebase.timeJumped, object: timebase, queue: nil) { @Sendable [weak self] _ in
      guard let self else { return }
      let host = CACurrentMediaTime()
      let time = CMTimebaseGetTime(timebase).seconds
      onMain { self.record(host, "tb jumped to \(String(format: "%.3f", time))") }
    })
  }
}

/// AVFoundation reports on whichever thread made the change; the main thread's own reports are handled at once.
func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
  if Thread.isMainThread {
    MainActor.assumeIsolated(body)
  } else {
    DispatchQueue.main.async { MainActor.assumeIsolated(body) }
  }
}

func num(_ value: Double) -> String {
  value == value.rounded() ? String(Int(value)) : String(format: "%g", value)
}
