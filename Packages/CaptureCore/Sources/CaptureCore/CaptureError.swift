import Foundation

/// Every failure the capture code can raise. Cases carry no recorded content, so they are safe to log.
public enum CaptureError: Error, Equatable, Sendable {
  case unsupportedAudioFormat
  case conversionFailed
  case keychain(status: Int32)
  case notASegment
  case unsupportedSegmentVersion(Int)
  case corruptSegment
  case nothingToExport
  case voiceDetectorUnavailable
}
