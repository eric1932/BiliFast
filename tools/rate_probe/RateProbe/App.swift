import AVFoundation
import AVKit
import SwiftUI
import UIKit

@main
struct RateProbeApp: App {
  var body: some Scene {
    WindowGroup {
      ProbeScreen().background(Color.black.ignoresSafeArea())
    }
  }
}

struct ProbeScreen: UIViewControllerRepresentable {
  func makeUIViewController(context: Context) -> ProbeViewController { ProbeViewController() }
  func updateUIViewController(_ controller: ProbeViewController, context: Context) {}
}

/// Launched with RP_MODE=auto (or RP_TRIALS set) it runs the trials and prints a table; with RP_MODE=manual it shows
/// the system player for its own speed menu; with neither it offers both. Every line goes to stdout (devicectl
/// --console, simctl --console-pty) and to Documents/rateprobe-<time>.log, each switch's numbers to the .jsonl.
@MainActor
final class ProbeViewController: UIViewController {
  private let videoBox = UIView()
  private let statusLabel = UILabel()
  private let textView = UITextView()
  private let buttons = UIStackView()
  private var lines: [String] = []
  private var link: CADisplayLink?
  private var run: TrialRun?
  private var server: MediaServer?
  private var port: UInt16 = 0
  private let log = ResultLog()
  private let environment = ProcessInfo.processInfo.environment

  override func viewDidLoad() {
    super.viewDidLoad()
    setvbuf(stdout, nil, _IOLBF, 0)
    view.backgroundColor = .black
    buildViews()
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    let link = CADisplayLink(target: self, selector: #selector(tick))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    link.add(to: .main, forMode: .common)
    self.link = link
    let server = MediaServer(root: Bundle.main.resourceURL!.appendingPathComponent("Media"))
    self.server = server
    server.start { port in
      DispatchQueue.main.async {
        MainActor.assumeIsolated { self.serverStarted(port) }
      }
    }
  }

  @objc private func tick() {
    run?.tick(CACurrentMediaTime())
  }

  private func serverStarted(_ port: UInt16?) {
    guard let port else {
      say("RP media server failed to start")
      return
    }
    self.port = port
    say(header())
    if environment["RP_MODE"] == "manual" {
      startManual(environment["RP_SOURCE"] == "mp4" ? .mp4 : .hls)
    } else if environment["RP_MODE"] == "auto" || environment["RP_TRIALS"] != nil {
      Task { await runAuto() }
    } else {
      statusLabel.text = "选一个"
      buttons.isHidden = false
    }
  }

  private func header() -> String {
    var name = utsname()
    uname(&name)
    let machine = withUnsafeBytes(of: name.machine) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
    let session = AVAudioSession.sharedInstance()
    let route = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+")
    let pitch = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")).audioTimePitchAlgorithm.rawValue
    let fps = view.window?.windowScene?.screen.maximumFramesPerSecond ?? 0
    return "RP device=\(machine) iOS=\(UIDevice.current.systemVersion) route=\(route) "
      + "outputLatency=\(Int(session.outputLatency * 1000))ms ioBuffer=\(Int(session.ioBufferDuration * 1000))ms "
      + "defaultPitch=\(pitch) display=\(fps)Hz"
  }

  // MARK: Automatic

  @objc private func autoTapped() {
    Task { await runAuto() }
  }

  private func runAuto() async {
    buttons.isHidden = true
    UIApplication.shared.isIdleTimerDisabled = true
    defer { UIApplication.shared.isIdleTimerDisabled = false }
    let names = environment["RP_TRIALS"].map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
    if let names {
      let unknown = names.filter { Trial.named($0) == nil }
      if !unknown.isEmpty { say("RP unknown trials: \(unknown.joined(separator: ","))") }
    }
    let trials = names.map { $0.compactMap(Trial.named) } ?? Trial.all
    let cycles = Int(environment["RP_CYCLES"] ?? "") ?? 3
    let rounds = max(1, Int(environment["RP_ROUNDS"] ?? "") ?? 1)
    var all: [SwitchResult] = []
    for round in 1...rounds {
      for (index, trial) in trials.enumerated() {
        statusLabel.text = "第 \(round)/\(rounds) 轮 · \(index + 1)/\(trials.count) · \(trial.name)"
        say("RP trial \(trial.name) round \(round): \(trial.summary)")
        all += await play(trial, round: round, cycles: cycles)
        try? await Task.sleep(for: .seconds(1))
      }
    }
    say("RP ===== ms, median/max; lost = wall time behind an instant switch over 1.5 s =====")
    Analysis.table(all).forEach { say("RPT " + $0) }
    say("RP done")
    statusLabel.text = "完成"
    // Launched by run.sh: ending lets `--console` return. The table stays in Documents.
    if environment["RP_MODE"] == "auto" { exit(0) }
  }

  private func play(_ trial: Trial, round: Int, cycles: Int) async -> [SwitchResult] {
    await withCheckedContinuation { continuation in
      let run = TrialRun(trial: trial, url: url(for: trial), cycles: cycles)
      run.onFinish = { [weak self, unowned run] error in
        if let error {
          self?.say("RP trial \(trial.name) ended early: \(error)")
          self?.say("RPE (last 20 s, ms since the trial began) " + run.recentEvents(20))
        }
        let results = Analysis.results(of: run, round: round)
        results.forEach { self?.report($0) }
        run.tearDown()
        self?.run = nil
        continuation.resume(returning: results)
      }
      self.run = run
      run.start(in: videoBox, parent: self)
    }
  }

  // MARK: Manual

  @objc private func manualHLSTapped() { startManual(.hls) }
  @objc private func manualMP4Tapped() { startManual(.mp4) }

  /// The system player with its own speed menu (⋯ → 播放速度); each rate it sets is measured like a switch.
  private func startManual(_ source: Source) {
    buttons.isHidden = true
    UIApplication.shared.isIdleTimerDisabled = true
    let trial = Trial.make("manual-\(source.rawValue)") {
      $0.renderer = .avkit
      $0.source = source
    }
    statusLabel.text = "手动：在系统播放器 ⋯ 菜单里切倍速（\(source.rawValue)）"
    say("RP manual \(trial.summary)")
    let run = TrialRun(trial: trial, url: url(for: trial), cycles: 0, manual: true)
    run.onManualChange = { [weak self, weak run] change in
      DispatchQueue.main.asyncAfter(deadline: .now() + Analysis.window + 0.2) {
        MainActor.assumeIsolated {
          guard let self, let run, let index = run.changes.firstIndex(where: { $0.host == change.host }) else { return }
          self.report(Analysis.result(of: run, index: index, round: 1))
        }
      }
    }
    self.run = run
    run.start(in: videoBox, parent: self)
  }

  // MARK: Output

  private func url(for trial: Trial) -> URL {
    switch trial.source {
    case .hls: URL(string: "http://127.0.0.1:\(port)/\(trial.codec)/master.m3u8")!
    case .hlsVideoOnly: URL(string: "http://127.0.0.1:\(port)/\(trial.codec)/master_vonly.m3u8")!
    case .mp4: Bundle.main.resourceURL!.appendingPathComponent("Media/\(trial.codec)/muxed.mp4")
    }
  }

  private func report(_ result: SwitchResult) {
    func ms(_ value: Double?) -> String { value.map { String(Int($0.rounded())) } ?? "-" }
    say("RPS \(result.trial) #\(result.index) \(num(Double(result.from)))>\(num(Double(result.to))) "
      + "gop+\(String(format: "%.2f", result.gopPosition)) io=\(String(format: "%.1f", result.ioBufferMs)) "
      + "tbStop=\(ms(result.tbStopMs))@\(ms(result.tbStopAtMs)) lost=\(ms(result.lostMs)) "
      + "freeze=\(ms(result.freezeMs))@\(ms(result.freezeAtMs)) settle=\(ms(result.settleMs)) "
      + "skip=\(ms(result.skipMs)) gap=\(ms(result.frameGapMs)) back=\(ms(result.backMs)) ctrl=\(ms(result.ctrlLostMs))/\(ms(result.ctrlFrameGapMs)) "
      + "call=\(String(format: "%.1f", result.callMs)) dropped=\(result.droppedFrames.map(String.init) ?? "-") "
      + "tb=\(result.timebaseRates)" + (result.leftPlaying.map { " left=\($0)" } ?? ""))
    say("RPE " + result.events.joined(separator: " | "))
    log.result(result)
  }

  private func say(_ line: String) {
    print(line)
    log.line(line)
    lines.append(line)
    if lines.count > 400 { lines.removeFirst(lines.count - 400) }
    textView.text = lines.joined(separator: "\n")
    textView.scrollRangeToVisible(NSRange(location: (textView.text as NSString).length - 1, length: 1))
  }

  private func buildViews() {
    videoBox.backgroundColor = .black
    statusLabel.textColor = .white
    statusLabel.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
    statusLabel.numberOfLines = 0
    statusLabel.text = "准备中…"
    textView.backgroundColor = .black
    textView.textColor = .systemGreen
    textView.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
    textView.isEditable = false
    buttons.axis = .vertical
    buttons.spacing = 12
    buttons.isHidden = true
    let choices: [(String, Selector)] = [
      ("自动 A/B（全部，约 12 分钟）", #selector(autoTapped)),
      ("系统播放器 · HLS（手动切倍速）", #selector(manualHLSTapped)),
      ("系统播放器 · MP4（手动切倍速）", #selector(manualMP4Tapped)),
    ]
    for (title, action) in choices {
      var configuration = UIButton.Configuration.filled()
      configuration.title = title
      let button = UIButton(configuration: configuration)
      button.addTarget(self, action: action, for: .touchUpInside)
      buttons.addArrangedSubview(button)
    }
    for item in [videoBox, statusLabel, textView, buttons] as [UIView] {
      item.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(item)
    }
    NSLayoutConstraint.activate([
      videoBox.topAnchor.constraint(equalTo: view.topAnchor),
      videoBox.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      videoBox.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      videoBox.heightAnchor.constraint(equalTo: videoBox.widthAnchor, multiplier: 9.0 / 16),
      statusLabel.topAnchor.constraint(equalTo: videoBox.bottomAnchor, constant: 8),
      statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
      statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
      textView.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 8),
      textView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
      textView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
      textView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      buttons.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      buttons.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -40),
    ])
  }
}

/// Documents/rateprobe-<time>.log (every line) and .jsonl (every switch), for `devicectl device copy from`.
final class ResultLog {
  private let text: FileHandle?
  private let json: FileHandle?

  init() {
    let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    let stem = "rateprobe-\(formatter.string(from: Date()))"
    let textURL = folder.appendingPathComponent("\(stem).log")
    let jsonURL = folder.appendingPathComponent("\(stem).jsonl")
    FileManager.default.createFile(atPath: textURL.path, contents: nil)
    FileManager.default.createFile(atPath: jsonURL.path, contents: nil)
    text = try? FileHandle(forWritingTo: textURL)
    json = try? FileHandle(forWritingTo: jsonURL)
  }

  func line(_ line: String) {
    text?.write(Data((line + "\n").utf8))
  }

  func result(_ result: SwitchResult) {
    let encoder = JSONEncoder()
    encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf",
                                                                  nan: "nan")
    guard let data = try? encoder.encode(result) else { return }
    json?.write(data + Data("\n".utf8))
  }
}
