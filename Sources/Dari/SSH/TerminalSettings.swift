import AppKit
import SwiftUI

/// Font settings shared by every SSH tab, kept in UserDefaults.
enum TerminalSettings {
    static let fontFamilyKey = "terminalFontFamily"
    static let fontSizeKey = "terminalFontSize"

    static let defaultSize: Double = 13
    static let sizeRange: ClosedRange<Double> = 8...36

    /// Empty means the system monospaced font (SF Mono).
    static var fontFamily: String {
        UserDefaults.standard.string(forKey: fontFamilyKey) ?? ""
    }

    static var fontSize: Double {
        let value = UserDefaults.standard.double(forKey: fontSizeKey)
        return value == 0 ? defaultSize : min(max(value, sizeRange.lowerBound), sizeRange.upperBound)
    }

    static func font(family: String = fontFamily, size: Double = fontSize) -> NSFont {
        let size = CGFloat(size)
        if !family.isEmpty,
           let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) {
            return font
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Installed font families whose Latin letters and digits share one width, for
    /// the picker. Measured rather than read from isFixedPitch: Korean coding fonts
    /// such as D2Coding have double-width Hangul and often lack that flag.
    static func monospacedFamilies() -> [String] {
        NSFontManager.shared.availableFontFamilies.filter { family in
            guard !family.hasPrefix("."),
                  let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: 12)
            else { return false }
            if font.isFixedPitch { return true }
            let widths = ["i", "W", "m", "0", "."].map {
                ($0 as NSString).size(withAttributes: [.font: font]).width
            }
            guard let first = widths.first, first > 0 else { return false }
            return widths.allSatisfy { abs($0 - first) < 0.01 }
        }
    }

    static func changeSize(by step: Double) {
        setSize(fontSize + step)
    }

    static func setSize(_ size: Double) {
        let clamped = min(max(size.rounded(), sizeRange.lowerBound), sizeRange.upperBound)
        UserDefaults.standard.set(clamped, forKey: fontSizeKey)
    }
}

// MARK: - Settings window

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
            TerminalSettingsView()
                .tabItem { Label("Terminal", systemImage: "terminal") }
        }
        .frame(width: 460)
    }
}

private struct TerminalSettingsView: View {
    @AppStorage(TerminalSettings.fontFamilyKey) private var family = ""
    @AppStorage(TerminalSettings.fontSizeKey) private var size = TerminalSettings.defaultSize
    @State private var families: [String] = []

    var body: some View {
        Form {
            Picker("Font", selection: $family) {
                Text("System Monospaced (SF Mono)").tag("")
                Divider()
                ForEach(families, id: \.self) { Text($0).tag($0) }
                // Keep a saved font selectable even if it has been uninstalled.
                if !family.isEmpty && !families.contains(family) {
                    Text("\(family) (not installed)").tag(family)
                }
            }

            Stepper(value: $size, in: TerminalSettings.sizeRange, step: 1) {
                HStack {
                    Text("Size")
                    Spacer()
                    Text("\(Int(size)) pt").monospacedDigit().foregroundColor(.secondary)
                }
            }

            Section("Preview") {
                Text("user@server:~$ ls -l 한글 파일.txt\n0O 1lI {}[] -> != 가나다라마바사")
                    .font(Font(TerminalSettings.font(family: family, size: size)))
                    .foregroundColor(Color(white: 0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 6))
            }

            Text("Applies to all SSH tabs, including open ones. In a tab, ⌘+ and ⌘- change the size and ⌘0 resets it.")
                .font(.callout)
                .foregroundColor(.secondary)
        }
        .formStyle(.grouped)
        .onAppear { families = TerminalSettings.monospacedFamilies() }
    }
}

// MARK: - Session menu items

struct TerminalTextSizeCommands: View {
    var body: some View {
        Button("Bigger Text") { TerminalSettings.changeSize(by: 1) }
            .keyboardShortcut("+", modifiers: .command)
        Button("Smaller Text") { TerminalSettings.changeSize(by: -1) }
            .keyboardShortcut("-", modifiers: .command)
        Button("Default Text Size") { TerminalSettings.setSize(TerminalSettings.defaultSize) }
            .keyboardShortcut("0", modifiers: .command)
    }
}
