import SwiftUI
import AppKit

struct RenameNodeView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var state: AppState

    let node: ConnectionNode
    @State private var name: String
    @FocusState private var nameFocused: Bool

    init(node: ConnectionNode) {
        self.node = node
        _name = State(initialValue: node.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(node.isFolder ? "Rename Folder" : "Rename Connection")
                .font(.headline)

            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onSubmit { commit() }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Rename") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { nameFocused = true }
    }

    private func commit() {
        // Finalize any in-progress IME composition (e.g. Korean 한글) so the
        // last syllable isn't dropped when Return/Rename is pressed mid-composition.
        commitPendingTextInput()
        // Let the committed text propagate to the binding before reading it.
        DispatchQueue.main.async {
            state.rename(node, to: name)
            dismiss()
        }
    }
}

/// Commits marked (composing) IME text in the focused text field and ends editing.
func commitPendingTextInput() {
    guard let window = NSApp.keyWindow else { return }
    if let textView = window.firstResponder as? NSTextView, textView.hasMarkedText() {
        textView.unmarkText()
        textView.inputContext?.discardMarkedText()
    }
    window.makeFirstResponder(nil)
}
