import SwiftUI
import SyncCore

/// Says who a voice is. Whoever processed the conversation then looks for the same voice in the other conversations.
struct SpeakerNameView: View {
  @Environment(\.dismiss) private var dismiss
  let speaker: Speaker
  let save: (_ name: String, _ isOwner: Bool) async -> Void

  @State private var name = ""
  @State private var isSaving = false

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Button("Esta voz es la mía") { submit("Usted", isOwner: true) }
        }
        Section {
          TextField("Nombre", text: $name)
            .textContentType(.name)
            .submitLabel(.done)
            .onSubmit { if canSave { submit(trimmed, isOwner: false) } }
        } header: {
          Text("Otra persona")
        } footer: {
          Text("La voz se buscará también en las demás conversaciones.")
        }
      }
      .disabled(isSaving)
      .navigationTitle(speaker.displayName)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Guardar") { submit(trimmed, isOwner: false) }.disabled(!canSave)
        }
      }
      .onAppear { if !speaker.isOwner { name = speaker.name ?? "" } }
    }
    .presentationDetents([.medium])
  }

  private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var canSave: Bool { !trimmed.isEmpty && trimmed.count <= 60 && !isSaving }

  private func submit(_ name: String, isOwner: Bool) {
    isSaving = true
    Task {
      await save(name, isOwner)
      dismiss()
    }
  }
}
