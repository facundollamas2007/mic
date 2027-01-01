import CaptureCore
import Foundation
import ProcessingCore
import UIKit

/// Measures what processing costs on this phone: `devicectl ... -- -benchmark 10` takes the last ten minutes with
/// voices. The result has the text that was heard, to judge its quality: it is left out of backups and deleted the next
/// time the app opens.
@MainActor
enum ProcessingBenchmark {
  struct Result: Codable {
    var stage = "starting"
    var hardware = ""
    var downloadSeconds = 0.0
    var loadSeconds = 0.0
    var audioSeconds = 0.0
    var recognizeSeconds = 0.0
    var peakMegabytes = 0.0
    var leastFreeMegabytes = Double.infinity
    var thermalState = 0
    var words = 0
    var speakers: [String: Double] = [:]
    var voices = 0
    var transcript = ""
    /// The same audio letting the model guess the language.
    var automaticTranscript = ""
    var failure: String?
  }

  static let file = URL.applicationSupportDirectory.appending(path: "benchmark.json")

  static func deleteResult() { try? FileManager.default.removeItem(at: file) }

  static func run(minutes: Double, hardware: SpeechEngine.Hardware, store: SegmentStore) async {
    UIApplication.shared.isIdleTimerDisabled = true
    defer { UIApplication.shared.isIdleTimerDisabled = false }
    var result = Result()
    result.hardware = hardware.rawValue
    let memory = MemoryWatch()
    let clock = ContinuousClock()
    func note(_ stage: String) {
      result.stage = stage
      (result.peakMegabytes, result.leastFreeMegabytes) = memory.read()
      result.thermalState = ProcessInfo.processInfo.thermalState.rawValue
      try? JSONEncoder().encode(result).write(to: file, options: [.atomic, .completeFileProtection])
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var copy = file
      try? copy.setResourceValues(values)
    }
    do {
      note("downloading")
      let models = try ModelStore(folder: .applicationSupportDirectory.appending(path: "Models"))
      result.downloadSeconds = try await clock.measure { try await models.download() }.inSeconds
      note("loading")
      var engine: SpeechEngine?
      result.loadSeconds = try await clock.measure {
        engine = try await SpeechEngine(folder: models.folder, hardware: hardware)
      }.inSeconds
      note("recognizing")

      var chosen: [StoredSegment] = []
      var seconds = 0.0
      for segment in try store.finishedSegments().reversed() where seconds < minutes * 60 {
        chosen.insert(segment, at: 0)
        seconds += try store.read(segment).duration
      }
      guard !chosen.isEmpty, let engine else { throw ProcessingError.modelsUnavailable }
      let clip = Clip(chosen, in: store)
      result.audioSeconds = seconds
      var heard: Recognition?
      result.recognizeSeconds = try await clock.measure { heard = try await engine.recognize(clip) }.inSeconds
      if let heard {
        result.words = heard.words.count
        result.voices = heard.voices.count
        for item in heard.activity {
          result.speakers[item.speaker, default: 0] += item.when.upperBound - item.when.lowerBound
        }
        result.transcript = heard.words.map(\.text).joined(separator: " ")
      }
      note("comparing")
      let guessed = try await engine.recognize(clip, language: .automatic)
      result.automaticTranscript = guessed.words.map(\.text).joined(separator: " ")
      note("done")
    } catch {
      result.failure = String(describing: error)
      note("failed")
    }
  }
}

extension Duration {
  fileprivate var inSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

/// Samples memory several times a second, because the peak is what gets an app closed.
private final class MemoryWatch: Sendable {
  private struct State {
    var peak = 0.0
    var least = Double.infinity
  }
  private let state = OSAllocatedUnfairLockBox(State())
  private let timer: any DispatchSourceTimer

  init() {
    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    self.timer = timer
    timer.schedule(deadline: .now(), repeating: 0.2)
    timer.setEventHandler { [state] in
      let used = Self.footprint()
      let free = Double(os_proc_available_memory()) / 1_048_576
      state.update {
        $0.peak = max($0.peak, used)
        $0.least = min($0.least, free)
      }
    }
    timer.resume()
  }

  deinit { timer.cancel() }

  func read() -> (peak: Double, least: Double) { state.get { ($0.peak, $0.least) } }

  private static func footprint() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return status == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
  }
}

private final class OSAllocatedUnfairLockBox<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value
  init(_ value: Value) { self.value = value }
  func update(_ change: (inout Value) -> Void) { lock.withLock { change(&value) } }
  func get<Answer>(_ read: (Value) -> Answer) -> Answer { lock.withLock { read(value) } }
}
