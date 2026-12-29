import CaptureCore
import SwiftUI

/// Recordings grouped by hour, to listen to them and check that nothing is missing.
struct RecordingsView: View {
  @Environment(CaptureController.self) private var controller
  @State private var hours: [Hour] = []
  @State private var exported: ExportedAudio?
  @State private var isExporting = false
  @State private var exportTask: Task<Void, Never>?
  @State private var problem: String?

  struct Hour: Identifiable {
    let id: Date
    let segments: [StoredSegment]
    var megabytes: Double { Double(segments.reduce(0) { $0 + $1.bytes }) / 1_000_000 }
  }

  var body: some View {
    List(hours) { hour in
      Button {
        exportTask = Task { await export(hour) }
      } label: {
        LabeledContent(
          hour.id.formatted(date: .abbreviated, time: .shortened),
          value: "\(hour.megabytes.formatted(.number.precision(.fractionLength(1)))) MB")
      }
      .disabled(isExporting)
    }
    .overlay {
      if hours.isEmpty { ContentUnavailableView("No hay grabaciones", systemImage: "waveform") }
      if isExporting { ProgressView("Preparando el audio") }
    }
    .navigationTitle("Grabaciones")
    .task { load() }
    .onDisappear { exportTask?.cancel() }
    .sheet(item: $exported, onDismiss: ExportedAudio.deleteAll) { audio in
      VStack(spacing: 16) {
        Text("El archivo que comparta no estará cifrado.").multilineTextAlignment(.center)
        ShareLink("Compartir o escuchar", item: audio.url)
          .buttonStyle(.borderedProminent)
      }
      .padding()
      .presentationDetents([.medium])
    }
    .alert("No se pudo completar la operación", isPresented: .constant(problem != nil), presenting: problem) { _ in
      Button("Aceptar") { problem = nil }
    } message: {
      Text($0)
    }
  }

  private func load() {
    guard let segments = try? controller.store?.segments() else {
      problem = "No se pudieron leer las grabaciones."
      return
    }
    let groups = Dictionary(grouping: segments) { segment in
      Calendar.current.dateInterval(of: .hour, for: segment.startedAt)?.start ?? segment.startedAt
    }
    hours = groups.map { Hour(id: $0.key, segments: $0.value) }.sorted { $0.id > $1.id }
  }

  private func export(_ hour: Hour) async {
    guard let store = controller.store else { return }
    isExporting = true
    defer { isExporting = false }
    do {
      let audio = try await ExportedAudio.make(from: hour.segments, startingAt: hour.id, store: store)
      // Without this screen there is no share sheet, and nothing else would delete the copy.
      if Task.isCancelled { audio.delete() } else { exported = audio }
    } catch { problem = "No se pudo descifrar o convertir el audio de esa hora." }
  }
}

/// A decrypted copy that exists only while the share sheet is open.
struct ExportedAudio: Identifiable, Sendable {
  let url: URL
  var id: URL { url }

  private static var root: URL { URL.temporaryDirectory.appending(path: "Export") }

  @concurrent
  static func make(from segments: [StoredSegment], startingAt hour: Date, store: SegmentStore) async throws -> Self {
    let folder = root.appending(path: UUID().uuidString)
    let protection = [FileAttributeKey.protectionKey: FileProtectionType.complete]
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: protection)
    let name = hour.formatted(
      .verbatim(
        "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))h",
        timeZone: .current, calendar: .current))
    let url = folder.appending(path: "\(name).m4a")
    do {
      try store.export(segments, to: url)
      try FileManager.default.setAttributes(protection, ofItemAtPath: url.path)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
    return ExportedAudio(url: url)
  }

  func delete() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

  static func deleteAll() { try? FileManager.default.removeItem(at: root) }
}
