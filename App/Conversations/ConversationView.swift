import SwiftUI
import SyncCore

struct ConversationView: View {
  @Environment(ConversationsController.self) private var library
  @Environment(\.dismiss) private var dismiss
  let id: UUID

  @State private var conversation: Conversation?
  @State private var isMissing = false
  @State private var onlySpeaker: String?
  @State private var naming: Speaker?
  @State private var isDeleting = false

  var body: some View {
    Group {
      if let conversation {
        content(conversation)
      } else if isMissing {
        ContentUnavailableView(
          "La conversación no está disponible", systemImage: "text.bubble",
          description: Text("Conéctese a la red de la computadora vinculada para descargarla."))
      } else {
        ProgressView()
      }
    }
    .navigationBarTitleDisplayMode(.inline)
    .task {
      conversation = await library.conversation(id)
      isMissing = conversation == nil
    }
    .sheet(item: $naming) { speaker in
      SpeakerNameView(speaker: speaker) { name, isOwner in
        if let updated = await library.name(speaker, in: id, as: name, isOwner: isOwner) { conversation = updated }
      }
    }
    .confirmationDialog("¿Eliminar la conversación?", isPresented: $isDeleting, titleVisibility: .visible) {
      Button("Eliminar", role: .destructive) {
        Task { if let conversation, await library.delete(conversation) { dismiss() } }
      }
    } message: {
      Text(
        "Se eliminarán el texto y el audio, en el teléfono y en la computadora que lo haya procesado. Esta acción no se puede deshacer."
      )
    }
  }

  private func content(_ conversation: Conversation) -> some View {
    List {
      Section("Personas") {
        ForEach(conversation.speakers) { speaker in
          Button {
            naming = speaker
          } label: {
            LabeledContent {
              Text(speaker.name == nil ? "Identificar" : speaker.isConfirmed ? "Confirmada" : "Por confirmar")
            } label: {
              Label(speaker.displayName, systemImage: "person.fill")
                .foregroundStyle(conversation.color(of: speaker))
            }
          }
        }
      }
      AnalysisSections(conversation: conversation)
      Section("Transcripción") {
        ForEach(rows(conversation)) { row in
          switch row {
          case .turn(let turn): TurnView(turn: turn, conversation: conversation)
          case .gap(let gap):
            Label(
              "Audio perdido: \(CaptureFormat.duration(Double(gap.endMs - gap.startMs) / 1000))",
              systemImage: "waveform.slash"
            )
            .font(.subheadline)
            .foregroundStyle(.orange)
          }
        }
      }
    }
    .navigationTitle(conversation.startedAt.formatted(date: .abbreviated, time: .shortened))
    .toolbar {
      Menu("Opciones", systemImage: "ellipsis") {
        Picker("Mostrar", selection: $onlySpeaker) {
          Text("Todas las personas").tag(String?.none)
          ForEach(conversation.speakers) { Text($0.displayName).tag(String?.some($0.label)) }
        }
        Button("Copiar transcripción", systemImage: "doc.on.doc") {
          UIPasteboard.general.string = conversation.plainText
        }
        Button("Eliminar", systemImage: "trash", role: .destructive) { isDeleting = true }
      }
    }
  }

  private enum Row: Identifiable {
    case turn(Turn)
    case gap(AudioGap)

    var id: String {
      switch self {
      case .turn(let turn): "turn-\(turn.id)"
      case .gap(let gap): "gap-\(gap.startMs)"
      }
    }
    var start: Int {
      switch self {
      case .turn(let turn): turn.startMs
      case .gap(let gap): gap.startMs
      }
    }
  }

  private func rows(_ conversation: Conversation) -> [Row] {
    let turns = conversation.turns.filter { onlySpeaker == nil || $0.speaker == onlySpeaker }
    return (turns.map(Row.turn) + conversation.gaps.map(Row.gap)).sorted { $0.start < $1.start }
  }
}

private struct TurnView: View {
  let turn: Turn
  let conversation: Conversation

  var body: some View {
    let speaker = conversation.speaker(of: turn)
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 6) {
        Text(speaker?.displayName ?? "No identificado").foregroundStyle(conversation.color(of: speaker)).bold()
        Text(Duration.milliseconds(turn.startMs).formatted(.time(pattern: .minuteSecond))).foregroundStyle(.secondary)
        if turn.isUncertain {
          Label("Atribución incierta", systemImage: "questionmark.circle").foregroundStyle(.secondary)
        }
      }
      .font(.footnote)
      Text(turn.text).textSelection(.enabled)
    }
  }
}

/// What the computer found in this conversation. Kinds with nothing are left out.
private struct AnalysisSections: View {
  let conversation: Conversation

  var body: some View {
    if let analysis = conversation.analysis {
      if !analysis.summary.isEmpty {
        Section(conversation.shown(analysis.title)) { Text(conversation.shown(analysis.summary)) }
      }
      section("Peleas", "bolt", analysis.fights) { FightRow(fight: $0, conversation: conversation) }
      ForEach(Analysis.Kind.allCases) { kind in
        section(kind.title, kind.symbol, analysis.notes(kind)) { NoteRow(note: $0, conversation: conversation) }
      }
      section("Temas", "text.alignleft", analysis.topics) { TopicRow(topic: $0, conversation: conversation) }
    } else {
      NotReadYet()
    }
  }

  @ViewBuilder
  private func section<Item: Hashable, Row: View>(
    _ title: String, _ symbol: String, _ items: [Item], @ViewBuilder row: @escaping (Item) -> Row
  ) -> some View {
    if !items.isEmpty {
      Section {
        ForEach(items, id: \.self) { item in VStack(alignment: .leading, spacing: 6) { row(item) } }
      } header: {
        Label(title, systemImage: symbol)
      }
    }
  }
}
