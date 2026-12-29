@preconcurrency import AVFoundation

/// The microphone through `AVCaptureSession`, delivering the same buffers as the audio engine.
final class CaptureSessionSource: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
  private let session = AVCaptureSession()
  private let queue = DispatchQueue(label: "com.facundollamas.mic.capture-session")
  private let deliver: @Sendable (AVReadOnlyAudioPCMBuffer, Date) -> Void

  init(deliver: @escaping @Sendable (AVReadOnlyAudioPCMBuffer, Date) -> Void) throws {
    self.deliver = deliver
    super.init()
    session.usesApplicationAudioSession = true
    session.automaticallyConfiguresApplicationAudioSession = true
    session.configuresApplicationAudioSessionToMixWithOthers = true
    guard let device = AVCaptureDevice.default(for: .audio) else { throw MicrophoneError.unavailable }
    let input = try AVCaptureDeviceInput(device: device)
    let output = AVCaptureAudioDataOutput()
    guard session.canAddInput(input), session.canAddOutput(output) else { throw MicrophoneError.unavailable }
    session.addInput(input)
    session.addOutput(output)
    output.setSampleBufferDelegate(self, queue: queue)
  }

  func start() throws {
    session.startRunning()
    guard session.isRunning else { throw MicrophoneError.unavailable }
  }

  func stop() { session.stopRunning() }

  func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection)
  {
    guard let description = sample.formatDescription?.audioStreamBasicDescription,
      let format = withUnsafePointer(to: description, { AVAudioFormat(streamDescription: $0) }),
      let buffer = AVAudioPCMBuffer(
        pcmFormat: format,
        frameCapacity: AVAudioFrameCount(sample.numSamples))
    else { return }
    buffer.frameLength = buffer.frameCapacity
    let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
      sample, at: 0, frameCount: Int32(sample.numSamples), into: buffer.mutableAudioBufferList)
    guard status == noErr else { return }
    let age = CMClockGetTime(CMClockGetHostTimeClock()).seconds - sample.presentationTimeStamp.seconds
    deliver(AVReadOnlyAudioPCMBuffer(copying: buffer), Date(timeIntervalSinceNow: -age))
  }
}
