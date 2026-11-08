import SwiftUI

struct PasswordPromptView: View {
    @EnvironmentObject var state: AppState
    @State private var password = ""
    @State private var saveInKeychain = true
    @State private var hasKeychainEntry = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 48))
                .foregroundColor(.accentColor)

            Text("Password Required")
                .font(.title2.bold())

            if let name = state.fileURL?.lastPathComponent {
                Text(name)
                    .font(.callout)
                    .foregroundColor(.secondary)
            }

            Text("This connections file is password-protected.")
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .focused($focused)
                .onSubmit { submit() }

            Toggle(isOn: $saveInKeychain) {
                HStack(spacing: 4) {
                    Image(systemName: "key.fill")
                        .foregroundColor(.secondary)
                        .font(.caption)
                    Text("Remember in Keychain")
                        .font(.callout)
                }
            }
            .frame(width: 280, alignment: .leading)

            if hasKeychainEntry {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.caption)
                    Text("A saved password exists — enter a new one to replace it.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(width: 280, alignment: .leading)
            }

            HStack(spacing: 12) {
                Button("Cancel") {
                    state.showPasswordPrompt = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Unlock") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(password.isEmpty)
            }
        }
        .padding(32)
        .frame(width: 400)
        .onAppear {
            focused = true
            if let url = state.fileURL {
                hasKeychainEntry = KeychainManager.loadMasterPassword(for: url) != nil
            }
        }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        state.retryWithPassword(password, saveInKeychain: saveInKeychain)
        password = ""
    }
}
