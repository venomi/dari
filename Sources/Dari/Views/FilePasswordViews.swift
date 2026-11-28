import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Import

/// Asks for the password of a protected connections file, then imports it.
struct ImportPasswordView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var state: AppState

    let request: ImportPasswordRequest
    @State private var password = ""
    @State private var message: String? = nil
    @State private var working = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 44))
                .foregroundColor(.accentColor)

            Text("Password Required")
                .font(.title2.bold())

            Text("“\(request.url.lastPathComponent)” is password-protected. Enter its password to import the connections.")
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .focused($focused)
                .onSubmit { submit() }

            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Import") { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty || working)
            }
        }
        .padding(28)
        .frame(width: 400)
        .onAppear { focused = true }
    }

    private func submit() {
        guard !password.isEmpty, !working else { return }
        working = true
        state.importFile(url: request.url, password: password) { outcome in
            working = false
            switch outcome {
            case .imported:
                dismiss()
            case .needsPassword:
                message = String(localized: "That password is not correct.")
                password = ""
                focused = true
            case .failed(let text):
                message = text
            }
        }
    }
}

// MARK: - Export

/// Asks for a password, then a destination, and writes the encrypted file.
struct ExportPasswordView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var state: AppState

    let request: ExportRequest
    @State private var password = ""
    @State private var confirmation = ""
    @State private var message: String? = nil
    @FocusState private var focused: Bool

    private var mismatch: Bool { !confirmation.isEmpty && password != confirmation }
    private var ready: Bool { !password.isEmpty && password == confirmation }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "square.and.arrow.up.on.square.fill")
                .font(.system(size: 40))
                .foregroundColor(.accentColor)

            Text(String(localized: "Export Connections"))
                .font(.title2.bold())

            Text("\(request.summary) will be saved as an encrypted mRemoteNG file. The password is needed to import or open it, and cannot be recovered.")
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                SecureField("Password", text: $password)
                    .focused($focused)
                SecureField("Confirm Password", text: $confirmation)
                    .onSubmit { export() }
            }
            .textFieldStyle(.roundedBorder)
            .frame(width: 280)

            if let text = mismatch ? String(localized: "The passwords do not match.") : message {
                Text(text)
                    .font(.callout)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Export…") { export() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready)
            }
        }
        .padding(28)
        .frame(width: 420)
        .onAppear { focused = true }
    }

    private func export() {
        guard ready else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.xml]
        panel.nameFieldStringValue = request.suggestedName
        panel.title = String(localized: "Export Connections")
        panel.prompt = String(localized: "Export")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try state.export(request.nodes, to: url, password: password)
            dismiss()
        } catch {
            message = String(localized: "Could not export: \(error.localizedDescription)")
        }
    }
}
