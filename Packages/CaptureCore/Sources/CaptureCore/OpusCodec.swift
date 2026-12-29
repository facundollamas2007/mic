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

/// Turns microphone buffers of any format into 16 kHz mono samples. Not thread safe: owned by `CapturePipeline`.
final class Resampler {
  private let converter: AVAudioConverter
  private let pcm: AVAudioFormat

  init(inputFormat: AVAudioFormat) throws {
    pcm = try OpusFormat.pcm()
    guard let converter = AVAudioConverter(from: inputFormat, to: pcm) else {
      throw CaptureError.unsupportedAudioFormat
    }
    converter.downmix = inputFormat.channelCount > 1
    self.converter = converter
  }

  func samples(from buffer: AVAudioPCMBuffer) throws -> [Float] {
    let ratio = OpusFormat.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
    guard let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: capacity) else {
      throw CaptureError.conversionFailed
    }
    try run(converter, input: buffer, into: output)
    guard let channel = output.floatChannelData?[0] else { return [] }
    return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
  }
}

/// Compresses 16 kHz mono samples. Not thread safe: owned by `CapturePipeline`.
final class OpusEncoder {
  private let encoder: AVAudioConverter
  private let pcm: AVAudioFormat
  private let opus: AVAudioFormat

  init() throws {
    pcm = try OpusFormat.pcm()
    opus = try OpusFormat.opus()
    guard let encoder = AVAudioConverter(from: pcm, to: opus) else { throw CaptureError.unsupportedAudioFormat }
    encoder.bitRate = OpusFormat.bitRate
    self.encoder = encoder
  }

  func encode(_ samples: [Float]) throws -> [Data] {
    guard !samples.isEmpty else { return [] }
    guard let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(samples.count)),
      let channel = buffer.floatChannelData?[0]
    else { throw CaptureError.conversionFailed }
    channel.update(from: samples, count: samples.count)
    buffer.frameLength = buffer.frameCapacity
    return try compress(buffer, ending: false)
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
