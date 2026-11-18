import AppKit
import Carbon

/// Local text composition for Mac remotes. macOS Screen Sharing types the
/// characters of the keys it receives without running its own input method, so
/// Korean (or any composed script) typed on the remote stays Latin. Instead this
/// Mac's input method composes the text and the finished characters go out as
/// keysyms (Unicode keysyms outside Latin-1). The syllable being composed shows
/// at the bottom of the session until it is finished.
extension VNCSessionView: NSTextInputClient {

    // Only Mac remotes compose here; other servers get raw keys.
    override var inputContext: NSTextInputContext? {
        remoteIsMac ? super.inputContext : nil
    }

    /// Sends the syllable being composed as it stands.
    func commitComposition() {
        guard !markedText.isEmpty else { return }
        let text = markedText
        markedText = ""
        inputContext?.discardMarkedText()
        send(text)
        updateCompositionLabel()
    }

    private func send(_ text: String) {
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n", "\r": tap(VNCKeymap.Keysym.returnKey)
            case "\t": tap(VNCKeymap.Keysym.tab)
            default:
                guard scalar.value >= 0x20, !(0xF700...0xF8FF).contains(scalar.value) else { continue }
                tap(VNCKeymap.keysym(for: scalar))
            }
        }
    }

    private func updateCompositionLabel() {
        let label = compositionLabel
        label.stringValue = markedText
        label.isHidden = markedText.isEmpty
        guard !markedText.isEmpty else { return }
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 12, height: label.frame.height + 6)
        label.frame = NSRect(x: 12, y: 12, width: size.width, height: size.height)
        label.alignment = .center
    }

    // MARK: - NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        markedText = ""
        updateCompositionLabel()
        send((string as? NSAttributedString)?.string ?? (string as? String) ?? "")
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedText = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        updateCompositionLabel()
    }

    func unmarkText() {
        commitComposition()
    }

    /// Keys the input method does not turn into text (arrows, Delete, Return,
    /// Escape, F-keys…) go to the server as keys.
    override func doCommand(by selector: Selector) {
        guard let event = interpretingEvent, let keysym = VNCKeymap.keysym(for: event) else { return }
        tap(keysym)
    }

    func hasMarkedText() -> Bool { !markedText.isEmpty }
    func markedRange() -> NSRange {
        markedText.isEmpty ? NSRange(location: NSNotFound, length: 0)
                           : NSRange(location: 0, length: (markedText as NSString).length)
    }
    func selectedRange() -> NSRange { NSRange(location: (markedText as NSString).length, length: 0) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    /// Where candidate windows (e.g. Hanja) appear: next to the composition label.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let rect = compositionLabel.isHidden ? NSRect(x: 12, y: 12, width: 1, height: 24) : compositionLabel.frame
        guard let window else { return .zero }
        return window.convertToScreen(convert(rect, to: nil))
    }
}

/// This Mac's keyboard input source, for switching Korean/English from the session.
enum LocalInputSource {
    /// Toggles between the first enabled Korean input source and the ASCII
    /// layout. Returns false when no Korean input source is enabled.
    @discardableResult
    static func toggleKorean() -> Bool {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return false }
        if isKorean(current) {
            guard let ascii = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue() else { return false }
            return TISSelectInputSource(ascii) == noErr
        }
        let filter = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
                      kTISPropertyInputSourceIsSelectCapable as String: true] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource],
              let korean = list.first(where: isKorean) else { return false }
        return TISSelectInputSource(korean) == noErr
    }

    private static func isKorean(_ source: TISInputSource) -> Bool {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) else { return false }
        let languages = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue() as? [String]
        return languages?.first == "ko"
    }
}
