import AVFAudio

/// The one audio format used for storage: mono Opus at 16 kHz, 20 ms packets.
public enum OpusFormat {
  public static let sampleRate = 16_000.0
  public static let framesPerPacket = 320
  public static let bitRate = 24_000

  static func pcm() throws -> AVAudioFormat {
    guard
      let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
    else { throw CaptureError.unsupportedAudioFormat }
    return format
  }

  static func opus() throws -> AVAudioFormat {
    var description = AudioStreamBasicDescription(
      mSampleRate: sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
      mFramesPerPacket: UInt32(framesPerPacket), mBytesPerFrame: 0, mChannelsPerFrame: 1,
      mBitsPerChannel: 0, mReserved: 0)
    guard let format = AVAudioFormat(streamDescription: &description) else {
      throw CaptureError.unsupportedAudioFormat
    }
    return format
  }
}

/// Resamples microphone buffers and compresses them. Not thread safe: owned by `CapturePipeline`.
final class OpusEncoder {
  private let resampler: AVAudioConverter
  private let encoder: AVAudioConverter
  private let pcm: AVAudioFormat
  private let opus: AVAudioFormat

  init(inputFormat: AVAudioFormat) throws {
    pcm = try OpusFormat.pcm()
    opus = try OpusFormat.opus()
    guard let resampler = AVAudioConverter(from: inputFormat, to: pcm),
      let encoder = AVAudioConverter(from: pcm, to: opus)
    else { throw CaptureError.unsupportedAudioFormat }
    resampler.downmix = inputFormat.channelCount > 1
    encoder.bitRate = OpusFormat.bitRate
    self.resampler = resampler
    self.encoder = encoder
  }

  func encode(_ buffer: AVAudioPCMBuffer) throws -> [Data] {
    let ratio = OpusFormat.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
    guard let resampled = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: capacity) else {
      throw CaptureError.conversionFailed
    }
    _ = try run(resampler, input: buffer, into: resampled)
    return try compress(resampled.frameLength > 0 ? resampled : nil, ending: false)
  }

  /// Flushes the codec so the last words of a segment are not lost.
  func finish() throws -> [Data] { try compress(nil, ending: true) }

  private func compress(_ input: AVAudioPCMBuffer?, ending: Bool) throws -> [Data] {
    var packets: [Data] = []
    var pending = input
    while true {
      let output = AVAudioCompressedBuffer(
        format: opus, packetCapacity: 50, maximumPacketSize: encoder.maximumOutputPacketSize)
      let status = try run(encoder, input: pending, into: output, ending: ending)
      pending = nil
      packets.append(contentsOf: output.packets)
      if status != .haveData || output.packetCount == 0 { return packets }
    }
  }
}

/// Turns stored packets back into PCM, for listening and export.
final class OpusDecoder {
  private let decoder: AVAudioConverter
  private let pcm: AVAudioFormat
  private let opus: AVAudioFormat

  init() throws {
    pcm = try OpusFormat.pcm()
    opus = try OpusFormat.opus()
    guard let decoder = AVAudioConverter(from: opus, to: pcm) else {
      throw CaptureError.unsupportedAudioFormat
    }
    self.decoder = decoder
  }

  func decode(_ packets: [Data]) throws -> AVAudioPCMBuffer {
    let largest = packets.map(\.count).max() ?? 0
    let frames = AVAudioFrameCount(packets.count * OpusFormat.framesPerPacket)
    guard largest > 0, let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: frames + 640) else {
      throw CaptureError.conversionFailed
    }
    let input = AVAudioCompressedBuffer(
      format: opus, packetCapacity: AVAudioPacketCount(packets.count), maximumPacketSize: largest)
    input.fill(with: packets)
    _ = try run(decoder, input: input, into: output)
    return output
  }
}

@discardableResult
private func run(
  _ converter: AVAudioConverter, input: AVAudioBuffer?, into output: AVAudioBuffer, ending: Bool = false
) throws -> AVAudioConverterOutputStatus {
  // The block runs synchronously inside `convert`, before this function returns.
  nonisolated(unsafe) var next = input
  var failure: NSError?
  let status = converter.convert(to: output, error: &failure) { _, inputStatus in
    guard let buffer = next else {
      inputStatus.pointee = ending ? .endOfStream : .noDataNow
      return nil
    }
    next = nil
    inputStatus.pointee = .haveData
    return buffer
  }
  guard status != .error else { throw CaptureError.conversionFailed }
  return status
}

extension AVAudioCompressedBuffer {
  fileprivate var packets: [Data] {
    guard let descriptions = packetDescriptions else { return [] }
    return (0..<Int(packetCount)).map { index in
      let packet = descriptions[index]
      return Data(bytes: data + Int(packet.mStartOffset), count: Int(packet.mDataByteSize))
    }
  }

  fileprivate func fill(with packets: [Data]) {
    var offset = 0
    for (index, packet) in packets.enumerated() {
      packet.copyBytes(to: (data + offset).assumingMemoryBound(to: UInt8.self), count: packet.count)
      packetDescriptions?[index] = AudioStreamPacketDescription(
        mStartOffset: Int64(offset), mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
      offset += packet.count
    }
    byteLength = UInt32(offset)
    packetCount = AVAudioPacketCount(packets.count)
  }
}
