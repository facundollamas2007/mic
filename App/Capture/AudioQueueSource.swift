import AVFAudio
import AudioToolbox

/// The microphone through an audio queue.
///
/// `AVAudioEngine` stops itself whenever the audio route changes, such as when the car connects, and has to be
/// started again, which iOS can refuse in the background. A queue keeps running through those changes and converts
/// whatever the hardware delivers to the format asked for here.
final class AudioQueueSource {
  /// Three buffers: one being filled, one waiting, one being read.
  private static let bufferCount = 3

  private var queue: AudioQueueRef?
  private let onStop: Unmanaged<StopHandler>

  private final class StopHandler: Sendable {
    let handle: @Sendable () -> Void
    init(_ handle: @escaping @Sendable () -> Void) { self.handle = handle }
  }

  init(
    sampleRate: Double, bufferSeconds: Double, onUnexpectedStop: @escaping @Sendable () -> Void,
    deliver: @escaping @Sendable (AVReadOnlyAudioPCMBuffer, AVAudioTime) -> Void
  ) throws {
    onStop = .passRetained(StopHandler(onUnexpectedStop))
    guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
      throw MicrophoneError.unavailable
    }
    let callbacks = DispatchQueue(label: "com.facundollamas.mic.audio-queue", qos: .userInitiated)
    try check(
      AudioQueueNewInputWithDispatchQueue(&queue, format.streamDescription, 0, callbacks) {
        queue, buffer, time, _, _ in
        let bytes = buffer.pointee.mAudioDataByteSize
        let frames = bytes / UInt32(MemoryLayout<Float>.size)
        if frames > 0, let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
          let target = copy.floatChannelData?[0]
        {
          memcpy(target, buffer.pointee.mAudioData, Int(bytes))
          copy.frameLength = frames
          deliver(AVReadOnlyAudioPCMBuffer(copying: copy), AVAudioTime(audioTimeStamp: time, sampleRate: sampleRate))
        }
        // Fails only once the queue is being closed, when nobody needs the buffer.
        AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
      })
    let size = UInt32(sampleRate * bufferSeconds) * UInt32(MemoryLayout<Float>.size)
    for _ in 0..<Self.bufferCount {
      var buffer: AudioQueueBufferRef?
      guard let queue else { throw MicrophoneError.unavailable }
      try check(AudioQueueAllocateBuffer(queue, size, &buffer))
      if let buffer { try check(AudioQueueEnqueueBuffer(queue, buffer, 0, nil)) }
    }
  }

  deinit {
    stop()
    onStop.release()
  }

  func start() throws {
    guard let queue else { throw MicrophoneError.unavailable }
    try check(AudioQueueStart(queue, nil))
    // iOS can stop a queue without any other notice, as when a car disconnects, and then suspends the app.
    try check(
      AudioQueueAddPropertyListener(queue, kAudioQueueProperty_IsRunning, Self.runningChanged, onStop.toOpaque()))
  }

  /// Harmless if it is already running or iOS refuses.
  func nudge() -> OSStatus { queue.map { AudioQueueStart($0, nil) } ?? noErr }

  func stop() {
    guard let queue else { return }
    AudioQueueRemovePropertyListener(queue, kAudioQueueProperty_IsRunning, Self.runningChanged, onStop.toOpaque())
    AudioQueueDispose(queue, true)
    self.queue = nil
  }

  private static let runningChanged: AudioQueuePropertyListenerProc = { context, queue, _ in
    var isRunning: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &isRunning, &size)
    guard isRunning == 0, let context else { return }
    Unmanaged<StopHandler>.fromOpaque(context).takeUnretainedValue().handle()
  }

  private func check(_ status: OSStatus) throws {
    guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
  }
}
