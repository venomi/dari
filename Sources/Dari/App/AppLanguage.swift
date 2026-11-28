import AppKit
import SwiftUI

/// The languages Dari is translated into. macOS picks an app's language at launch
/// from the AppleLanguages setting, so a change applies after a restart.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system = ""
    case english = "en"
    case korean = "ko"
    case japanese = "ja"
    case chineseSimplified = "zh-Hans"
    case chineseTraditional = "zh-Hant"
    case german = "de"
    case french = "fr"
    case spanish = "es"
    case portugueseBrazil = "pt-BR"
    case russian = "ru"

    var id: String { rawValue }

    /// Each language in its own script, so people can find theirs in any UI language.
    var nativeName: String {
        switch self {
        case .system: return ""
        case .english: return "English"
        case .korean: return "한국어"
        case .japanese: return "日本語"
        case .chineseSimplified: return "简体中文"
        case .chineseTraditional: return "繁體中文"
        case .german: return "Deutsch"
        case .french: return "Français"
        case .spanish: return "Español"
        case .portugueseBrazil: return "Português (Brasil)"
        case .russian: return "Русский"
        }
    }

    static let storageKey = "appLanguage"
    private static let appleLanguagesKey = "AppleLanguages"

    static var selected: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .system
    }

    /// Records the choice where macOS reads it at the next launch.
    static func select(_ language: AppLanguage) {
        let defaults = UserDefaults.standard
        defaults.set(language.rawValue, forKey: storageKey)
        if language == .system {
            defaults.removeObject(forKey: appleLanguagesKey)
        } else {
            defaults.set([language.rawValue], forKey: appleLanguagesKey)
        }
    }

    /// Starts a new copy of the app, then quits this one.
    static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            DispatchQueue.main.async {
                if error == nil { NSApp.terminate(nil) }
            }
        }
    }
}

struct GeneralSettingsView: View {
    @State private var language = AppLanguage.selected
    @AppStorage(UpdateChecker.automaticKey) private var checkUpdates = true
    @State private var askRestart = false

    var body: some View {
        Form {
            Picker("Language", selection: $language) {
                Text("System Default").tag(AppLanguage.system)
                Divider()
                ForEach(AppLanguage.allCases.filter { $0 != .system }) { lang in
                    Text(verbatim: lang.nativeName).tag(lang)
                }
            }
            .onChange(of: language) { newValue in
                guard newValue != AppLanguage.selected else { return }
                AppLanguage.select(newValue)
                askRestart = true
            }

            Text("The new language is used after Dari restarts.")
                .font(.callout)
                .foregroundColor(.secondary)

            Section {
                Toggle("Check for Updates Automatically", isOn: $checkUpdates)
                HStack {
                    Text("Once a day, Dari asks GitHub whether a newer release has been published. Nothing is downloaded without asking.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("Check Now") { UpdateChecker.checkNow() }
                }
            }
        }
        .formStyle(.grouped)
        .alert("Restart Dari now?", isPresented: $askRestart) {
            Button("Restart Now") { AppLanguage.relaunch() }
            Button("Later", role: .cancel) {}
        } message: {
            Text("Open sessions will be disconnected.")
        }
    }
}
