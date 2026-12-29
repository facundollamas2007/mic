import AVFAudio
import CaptureCore
import Foundation
import Testing

/// Records noise through the real pipeline, as the phone would.
func record(seconds: Int, at date: Date, in store: SegmentStore) async throws {
  let pipeline = CapturePipeline(store: store, detector: nil, now: 0)
  let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
  for second in 0..<seconds {
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
    pcm.frameLength = 48_000
    for frame in 0..<48_000 { pcm.floatChannelData?[0][frame] = Float.random(in: -0.2...0.2) }
    _ = try await pipeline.consume(
      AVReadOnlyAudioPCMBuffer(copying: pcm), capturedAt: date + Double(second), now: Double(second))
  }
  try await pipeline.finish()
}
