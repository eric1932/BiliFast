import Foundation

/// What one switch did to the playhead, measured over the `window` after the call, with the same measures taken over
/// a stretch just before it (`ctrl…`) as the noise floor.
struct SwitchResult: Codable {
  var trial: String
  var round: Int
  var index: Int
  var from: Float
  var to: Float
  var mediaAt: Double
  /// Seconds since the GOP's keyframe (make_media.sh's ffprobe list).
  var gopPosition: Double
  /// AVAudioSession's IO buffer when the switch was made.
  var ioBufferMs: Double
  /// How long the rate call itself held the main thread.
  var callMs: Double
  /// Wall time the playhead fell behind an instant switch over the window.
  var lostMs: Double?
  /// The timebase's own account of the stop: from its rate set to 0 until set to the new rate (its notifications),
  /// and when the stop began after the call. Independent of the sampler; nil without a stop.
  var tbStopMs: Double?
  var tbStopAtMs: Double?
  /// The longest stretch in which the playhead (the item's timebase, sampled every 2 ms off the main thread) stood
  /// still, and when it began after the call.
  var freezeMs: Double
  var freezeAtMs: Double
  /// Until the playhead kept to the new rate (within 15 %) for 0.25 s.
  var settleMs: Double
  /// The playhead jumped back this far.
  var backMs: Double
  /// The playhead jumped ahead of the faster rate by this much media time: skipped picture and sound.
  var skipMs: Double
  /// The longest wait for a new frame from the video output; nil without one. Read on the main thread at each display
  /// frame through itemTime(forHostTime:), so it follows the same timebase and a busy main thread lengthens it.
  var frameGapMs: Double?
  var ctrlLostMs: Double?
  var ctrlFreezeMs: Double
  var ctrlFrameGapMs: Double?
  /// Dropped frames by the access log, from this switch to the next.
  var droppedFrames: Int?
  /// The first timeControlStatus other than playing in the window.
  var leftPlaying: String?
  /// The timebase's rate, then every rate it was set to in the window: 1>0>2 is a stop on the way.
  var timebaseRates: String
  var events: [String]
}

enum Analysis {
  static let window = 1.5

  @MainActor static func results(of run: TrialRun, round: Int) -> [SwitchResult] {
    run.changes.indices.map { result(of: run, index: $0, round: round) }
  }

  @MainActor static func result(of run: TrialRun, index: Int, round: Int) -> SwitchResult {
    let change = run.changes[index]
    let next = index + 1 < run.changes.count ? run.changes[index + 1] : nil
    let samples = run.samples
    let start = change.host
    let control = start - window - 0.2
    let (freezeMs, freezeAt) = freeze(from: start, slowest: min(change.from, change.to), in: samples)
    let nearby = run.events.filter { $0.host >= start - 0.1 && $0.host <= start + window }
    let left = nearby.first { $0.host > start && $0.text.hasPrefix("tcs=") && !$0.text.hasPrefix("tcs=playing") }
    let stop = timebaseStop(after: start, in: nearby)
    let rates = nearby.filter { $0.host >= start && $0.text.hasPrefix("tb rate=") }
      .map { String($0.text.dropFirst(8).prefix { $0 != " " }) }
    var dropped: Int?
    if let before = change.dropped, let after = next?.dropped ?? run.droppedFrames() { dropped = after - before }
    return SwitchResult(
      trial: run.trial.name, round: round, index: index + 1, from: change.from, to: change.to,
      mediaAt: change.media,
      gopPosition: run.gopPosition(of: change.media),
      ioBufferMs: change.ioBufferMs,
      callMs: change.callMs,
      lostMs: lost(from: start, rate: change.to, in: samples),
      tbStopMs: stop?.0, tbStopAtMs: stop?.1,
      freezeMs: freezeMs, freezeAtMs: freezeAt,
      settleMs: settle(from: start, rate: change.to, in: samples),
      backMs: back(from: start, in: samples),
      skipMs: skip(from: start, fastest: max(change.from, change.to), in: samples),
      frameGapMs: run.hasOutput ? frameGap(from: start, in: run.frames) : nil,
      ctrlLostMs: lost(from: control, rate: change.from, in: samples),
      ctrlFreezeMs: freeze(from: control, slowest: change.from, in: samples).0,
      ctrlFrameGapMs: run.hasOutput ? frameGap(from: control, in: run.frames) : nil,
      droppedFrames: dropped,
      leftPlaying: left?.text,
      timebaseRates: ([num(Double(change.from))] + rates).joined(separator: ">"),
      events: nearby.map { "\(Int(((($0.host - start) * 1000)).rounded()))ms \($0.text)" })
  }

  /// From the first "tb rate=0" after `start` to the next nonzero rate: (length, start after the call) in ms.
  static func timebaseStop(after start: Double, in events: [Event]) -> (Double, Double)? {
    let after = events.filter { $0.host >= start }
    guard let stopped = after.firstIndex(where: { $0.text.hasPrefix("tb rate=0 ") || $0.text == "tb rate=0" }),
          let resumed = after[(stopped + 1)...].first(where: { $0.text.hasPrefix("tb rate=") }) else { return nil }
    return ((resumed.host - after[stopped].host) * 1000, (after[stopped].host - start) * 1000)
  }

  static func media(at time: Double, in samples: [Sample]) -> Double? {
    guard let first = samples.first, let last = samples.last, time >= first.host, time <= last.host else { return nil }
    var low = 0
    var high = samples.count - 1
    while low < high {
      let mid = (low + high + 1) / 2
      if samples[mid].host <= time { low = mid } else { high = mid - 1 }
    }
    let a = samples[low]
    guard low + 1 < samples.count else { return a.media }
    let b = samples[low + 1]
    guard b.host > a.host else { return a.media }
    return a.media + (b.media - a.media) * (time - a.host) / (b.host - a.host)
  }

  static func lost(from start: Double, rate: Float, in samples: [Sample]) -> Double? {
    guard let a = media(at: start, in: samples), let b = media(at: start + window, in: samples) else { return nil }
    return (window - (b - a) / Double(rate)) * 1000
  }

  /// Neighbouring samples whose span overlaps [start, start + window].
  static func pairs(from start: Double, in samples: [Sample]) -> [(Sample, Sample)] {
    guard samples.count >= 2 else { return [] }
    var out: [(Sample, Sample)] = []
    for i in 1..<samples.count where samples[i].host > start && samples[i - 1].host < start + window {
      out.append((samples[i - 1], samples[i]))
    }
    return out
  }

  /// The longest stretch where the playhead moved at under a tenth of the slower rate: its length and its start
  /// after `start`, in ms.
  static func freeze(from start: Double, slowest: Float, in samples: [Sample]) -> (Double, Double) {
    var best = (0.0, 0.0)
    var runStart: Double?
    for (a, b) in pairs(from: start, in: samples) {
      let frozen = b.media - a.media < 0.1 * Double(slowest) * (b.host - a.host)
      guard frozen else {
        runStart = nil
        continue
      }
      let begin = runStart ?? max(a.host, start)
      runStart = begin
      let length = min(b.host, start + window) - begin
      if length > best.0 { best = (length, begin - start) }
    }
    return (best.0 * 1000, best.1 * 1000)
  }

  static func settle(from start: Double, rate: Float, in samples: [Sample]) -> Double {
    let target = Double(rate)
    var candidate: Double?
    for (a, b) in pairs(from: start, in: samples) {
      let speed = (b.media - a.media) / (b.host - a.host)
      guard abs(speed - target) <= 0.15 * target else {
        candidate = nil
        continue
      }
      let begin = candidate ?? a.host
      candidate = begin
      if b.host - begin >= 0.25 { return max(0, begin - start) * 1000 }
    }
    return window * 1000
  }

  static func back(from start: Double, in samples: [Sample]) -> Double {
    (pairs(from: start, in: samples).map { a, b in max(0, a.media - b.media) }.max() ?? 0) * 1000
  }

  static func skip(from start: Double, fastest: Float, in samples: [Sample]) -> Double {
    (pairs(from: start, in: samples).map { a, b in max(0, (b.media - a.media) - Double(fastest) * (b.host - a.host)) }
      .max() ?? 0) * 1000
  }

  static func frameGap(from start: Double, in frames: [Double]) -> Double? {
    guard !frames.isEmpty else { return nil }
    let end = start + window
    var last = frames.last { $0 <= start } ?? start
    var longest = 0.0
    for host in frames where host > start && host <= end {
      longest = max(longest, host - last)
      last = host
    }
    return max(longest, end - last) * 1000
  }

  /// Median/max of each measure, per trial and direction; `stopped` counts switches whose timebase went through 0.
  static func table(_ results: [SwitchResult]) -> [String] {
    func cell(_ values: [Double]) -> String {
      guard !values.isEmpty else { return "-" }
      let sorted = values.sorted()
      return "\(Int(sorted[sorted.count / 2].rounded()))/\(Int(sorted[sorted.count - 1].rounded()))"
    }
    func pad(_ text: String, _ width: Int) -> String {
      text.padding(toLength: max(width, text.count + 1), withPad: " ", startingAt: 0)
    }
    var lines = [pad("trial", 13) + pad("switch", 8) + pad("n", 3) + pad("stopped", 8) + pad("tbStop", 9)
      + pad("freeze", 9) + pad("lost", 9) + pad("skip", 9) + pad("back", 9) + pad("frameGap", 9) + pad("left", 5)
      + "ctrlFreeze"]
    var names: [String] = []
    for result in results where !names.contains(result.trial) { names.append(result.trial) }
    for name in names {
      for up in [true, false] {
        let group = results.filter { $0.trial == name && ($0.to > $0.from) == up }
        guard let first = group.first else { continue }
        lines.append(pad(name, 13) + pad("\(num(Double(first.from)))>\(num(Double(first.to)))", 8)
          + pad("\(group.count)", 3) + pad("\(group.filter { $0.tbStopMs != nil }.count)", 8)
          + pad(cell(group.compactMap(\.tbStopMs)), 9) + pad(cell(group.map(\.freezeMs)), 9)
          + pad(cell(group.compactMap(\.lostMs)), 9) + pad(cell(group.map(\.skipMs)), 9)
          + pad(cell(group.map(\.backMs)), 9) + pad(cell(group.compactMap(\.frameGapMs)), 9)
          + pad("\(group.filter { $0.leftPlaying != nil }.count)", 5) + cell(group.map(\.ctrlFreezeMs)))
      }
    }
    return lines
  }
}
