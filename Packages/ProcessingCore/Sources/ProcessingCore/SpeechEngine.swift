import CoreML
import FluidAudio
import Foundation

/// Transcribes, separates speakers and fingerprints voices on this device.
public actor SpeechEngine {
  public enum Hardware: String, Sendable {
    /// Fast, but in the background iOS only allows it with a special permission.
    case neuralEngine
    case processor

    var units: MLComputeUnits { self == .neuralEngine ? .cpuAndNeuralEngine : .cpuOnly }
  }

  public enum Language: String, Sendable {
    case spanish
    case automatic
  }

  private static let rate = 16_000.0
  /// Audio given to the transcriber at once.
  private static let transcriptionSeconds = 120.0
  /// About what the model hears in one go. Shorter audio gains nothing from being cut again.
  private static let shortSeconds = 35.0
  private static let speakerNames = ["A", "B", "C", "D", "E", "F", "G", "H"]

  private let transcriber = CoherePipeline()
  private let models: CoherePipeline.LoadedModels
  private let diarizer: Nemotron3Diarizer
  /// Not declared safe to share by its authors. It never leaves this actor, and `isBusy` keeps out a second call.
  private nonisolated(unsafe) let fingerprinter: OfflineDiarizerManager
  private var isBusy = false
  private var language = Language.spanish

  /// `folder` is where `ModelStore` keeps the models.
  public init(folder: URL, hardware: Hardware) async throws {
    let transcriberFolder = folder.appending(path: "transcriber")
    models = try await CoherePipeline.loadModels(
      encoderDir: transcriberFolder, decoderDir: transcriberFolder, vocabDir: transcriberFolder,
      model: .transcribe2Nano, computeUnits: hardware.units, alignmentComputeUnits: .cpuOnly)

    guard let config = Nemotron3Config.preset(named: "c128-split-w8a8") else {
      throw ProcessingError.modelsUnavailable
    }
    diarizer = Nemotron3Diarizer(
      config: config,
      models: try await Nemotron3Models.load(
        config: config, directory: folder.appending(path: "speakers"), computeUnits: hardware.units))

    let configuration = MLModelConfiguration()
    configuration.computeUnits = hardware.units
    let voices = folder.appending(path: "voices")
    func load(_ name: String) throws -> MLModel {
      try MLModel(contentsOf: voices.appending(path: "\(name).mlmodelc"), configuration: configuration)
    }
    fingerprinter = OfflineDiarizerManager()
    fingerprinter.initialize(
      models: OfflineDiarizerModels(
        segmentationModel: try load("Segmentation"), fbankModel: try load("FBank"),
        embeddingModel: try load("Embedding"), pldaRhoModel: try load("PldaRho"),
        // Only used to group voices, which is not done here.
        pldaPsi: [], compilationDuration: 0))
  }

  /// The language is told, not guessed: with muffled audio from a pocket the model mistook it even in long stretches
  /// and wrote words of other languages. Phrases in English inside a conversation are still understood.
  public func recognize(_ clip: Clip, language: Language = .spanish) async throws -> Recognition {
    self.language = language
    guard !isBusy else { throw ProcessingError.busy }
    isBusy = true
    defer { isBusy = false }
    var clock = PieceClock()
    var probabilities: [Float] = []
    var words: [Recognition.Word] = []
    var waiting: [Float] = []
    var waitingStart = 0.0
    diarizer.reset()

    for piece in clip.pieces {
      try Task.checkCancellation()
      let samples = try piece.samples()
      let seconds = Double(samples.count) / Self.rate
      let isContinuous = abs(clock.clipTime(clock.length) - piece.offset) < 1
      if !isContinuous, !waiting.isEmpty {
        words += try await transcribe(waiting, start: waitingStart, clock: clock)
        waiting = []
      }
      if waiting.isEmpty { waitingStart = clock.length }
      clock.add(offset: piece.offset, seconds: seconds)

      diarizer.appendAudio(samples)
      for chunk in try diarizer.processBufferedAudio() { probabilities += chunk.probabilities }

      waiting += samples
      while Double(waiting.count) / Self.rate > Self.transcriptionSeconds {
        let limit = Int(Self.transcriptionSeconds * Self.rate)
        let cut = QuietCut.index(in: Array(waiting[..<limit]), search: Int(20 * Self.rate))
        words += try await transcribe(Array(waiting[..<cut]), start: waitingStart, clock: clock)
        waiting.removeFirst(cut)
        waitingStart += Double(cut) / Self.rate
      }
    }
    if !waiting.isEmpty { words += try await transcribe(waiting, start: waitingStart, clock: clock) }
    for chunk in try diarizer.finishStream() { probabilities += chunk.probabilities }

    let segments = Nemotron3Diarizer.segments(probabilities: probabilities, frameCount: probabilities.count / 8)
    let activity = segments.flatMap { segment in
      clock.clipRanges(Double(segment.startSeconds)..<Double(segment.endSeconds)).map {
        Recognition.Activity(speaker: Self.speakerNames[segment.speakerIndex], when: $0)
      }
    }
    return Recognition(words: words, activity: activity, voices: try await fingerprints(of: activity, in: clip))
  }

  private func transcribe(_ samples: [Float], start: Double, clock: PieceClock) async throws -> [Recognition.Word] {
    let result = try await transcriber.transcribeLong(
      audio: samples, models: models, language: language == .spanish ? .spanish : nil,
      chunking: .pauseAligned(), skipSilentWindows: true)
    if result.alignmentError != nil || result.cappedWindows > 0 {
      let seconds = Double(samples.count) / Self.rate
      if seconds > Self.shortSeconds {
        // Repeated in halves, so that only the stretch with the problem is affected.
        let cut = QuietCut.index(in: Array(samples[..<(samples.count * 2 / 3)]), search: samples.count / 3)
        let rest = Array(samples[cut...])
        return try await transcribe(Array(samples[..<cut]), start: start, clock: clock)
          + transcribe(rest, start: start + Double(cut) / Self.rate, clock: clock)
      }
      if result.alignmentError != nil {
        return GuessedTimes.words(in: result.text, seconds: seconds).map { word in
          let begin = clock.clipTime(start + word.when.lowerBound)
          return Recognition.Word(
            text: word.text, when: begin..<(begin + word.when.upperBound - word.when.lowerBound), isApproximate: true)
        }
      }
    }
    return (result.wordTimings ?? []).map { word in
      let begin = clock.clipTime(start + word.startTime)
      return Recognition.Word(
        text: word.word, when: begin..<max(begin + 0.01, begin + word.endTime - word.startTime))
    }
  }

  private func fingerprints(of activity: [Recognition.Activity], in clip: Clip) async throws -> [String: [Float]] {
    var audio: [String: [[Float]]] = [:]
    let spans = CleanSpeech.spans(in: activity)
    // One pass over the pieces, because each one has to be decrypted and decoded again.
    for piece in clip.pieces {
      var samples: [Float]?
      for (speaker, ranges) in spans {
        for range in ranges where range.lowerBound >= piece.offset {
          let first = Int((range.lowerBound - piece.offset) * Self.rate)
          let last = first + Int((range.upperBound - range.lowerBound) * Self.rate)
          // A piece lasts about a minute; do not load the ones that cannot hold the range.
          guard range.lowerBound - piece.offset < 90 else { continue }
          let loaded = try samples ?? piece.samples()
          samples = loaded
          if last <= loaded.count { audio[speaker, default: []].append(Array(loaded[first..<last])) }
        }
      }
    }
    var result: [String: [Float]] = [:]
    for (speaker, parts) in audio {
      var position = 0.0
      let ranges = parts.map { part in
        defer { position += Double(part.count) / Self.rate }
        return position..<position + Double(part.count) / Self.rate
      }
      let vectors = try await fingerprinter.embedSpans(
        audioSource: ArrayAudioSampleSource(samples: parts.flatMap(\.self)), spans: ranges)
      result[speaker] = Self.average(vectors)
    }
    return result
  }

  /// Mean of the directions, so a loud stretch does not weigh more than a quiet one.
  static func average(_ vectors: [[Float]]) -> [Float] {
    guard let size = vectors.first?.count else { return [] }
    var sum = [Float](repeating: 0, count: size)
    for vector in vectors {
      let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
      guard length > 0 else { continue }
      for index in sum.indices { sum[index] += vector[index] / length }
    }
    let length = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
    return length > 0 ? sum.map { $0 / length } : sum
  }
}
