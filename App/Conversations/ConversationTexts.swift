import SwiftUI
import SyncCore

extension Speaker {
  /// "Persona B" until someone says who it is.
  var displayName: String { isOwner ? "Usted" : name ?? "Persona \(label)" }
}

extension Conversation {
  /// One system color per person. The owner is always the accent color.
  func color(of speaker: Speaker?) -> Color {
    guard let speaker else { return .secondary }
    if speaker.isOwner { return .accentColor }
    let palette: [Color] = [.green, .purple, .orange, .pink, .teal, .brown, .indigo, .mint]
    let others = speakers.filter { !$0.isOwner }
    return palette[(others.firstIndex(of: speaker) ?? 0) % palette.count]
  }

  /// Plain text to copy. It says how reliable it is, because whoever reads it cannot hear the audio.
  var plainText: String {
    let title = startedAt.formatted(date: .long, time: .shortened)
    let lines = turns.map { turn in
      let time = Duration.milliseconds(turn.startMs).formatted(.time(pattern: .hourMinuteSecond))
      let name = speaker(of: turn)?.displayName ?? "No identificado"
      return "[\(time)] \(name)\(turn.isUncertain ? " (atribución incierta)" : ""): \(turn.text)"
    }
    return """
      Conversación del \(title)
      Transcripción automática: puede contener errores en las palabras y en quién las dijo.

      \(lines.joined(separator: "\n"))
      """
  }
}

extension ConversationSummary {
  var people: String {
    speakers.isEmpty ? "Sin personas identificadas" : speakers.map(\.displayName).formatted(.list(type: .and))
  }
}
