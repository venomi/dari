import AppKit
import Carbon

/// Maps Mac key events to the X11 keysyms that VNC sends.
enum VNCKeymap {
    enum Keysym {
        static let shiftLeft: UInt32 = 0xFFE1
        static let shiftRight: UInt32 = 0xFFE2
        static let controlLeft: UInt32 = 0xFFE3
        static let controlRight: UInt32 = 0xFFE4
        static let capsLock: UInt32 = 0xFFE5
        static let altLeft: UInt32 = 0xFFE9
        static let altRight: UInt32 = 0xFFEA
        static let superLeft: UInt32 = 0xFFEB
        static let superRight: UInt32 = 0xFFEC
        static let hangul: UInt32 = 0xFF31
        static let space: UInt32 = 0x0020
        static let returnKey: UInt32 = 0xFF0D
        static let tab: UInt32 = 0xFF09
    }

    /// Keys that have no character, by NSEvent.keyCode.
    private static let special: [UInt16: UInt32] = [
        0x24: 0xFF0D,   // Return
        0x4C: 0xFF8D,   // keypad Enter
        0x30: 0xFF09,   // Tab
        0x33: 0xFF08,   // Delete → BackSpace
        0x75: 0xFFFF,   // Forward Delete
        0x35: 0xFF1B,   // Escape
        0x72: 0xFF63,   // Help → Insert
        0x68: 0xFF31,   // Han/Eng on Apple Korean keyboards → Hangul
        0x66: 0xFF34,   // Hanja on Apple Korean keyboards → Hangul_Hanja
        0x73: 0xFF50,   // Home
        0x77: 0xFF57,   // End
        0x74: 0xFF55,   // Page Up
        0x79: 0xFF56,   // Page Down
        0x7B: 0xFF51,   // Left
        0x7E: 0xFF52,   // Up
        0x7C: 0xFF53,   // Right
        0x7D: 0xFF54,   // Down
        0x7A: 0xFFBE, 0x78: 0xFFBF, 0x63: 0xFFC0, 0x76: 0xFFC1,   // F1-F4
        0x60: 0xFFC2, 0x61: 0xFFC3, 0x62: 0xFFC4, 0x64: 0xFFC5,   // F5-F8
        0x65: 0xFFC6, 0x6D: 0xFFC7, 0x67: 0xFFC8, 0x6F: 0xFFC9,   // F9-F12
    ]

    /// Keysym for a key press, or nil when the key produces nothing to send.
    static func keysym(for event: NSEvent) -> UInt32? {
        if let keysym = special[event.keyCode] { return keysym }
        let shift = event.modifierFlags.contains(.shift)
        guard var scalar = event.charactersIgnoringModifiers?.unicodeScalars.first else {
            return latinScalar(keyCode: event.keyCode, shift: shift).map(keysym(for:))
        }
        // Input methods such as Korean report their own letters; send the Latin key
        // instead so the remote computer's input method composes the text.
        if isComposedScript(scalar), let latin = latinScalar(keyCode: event.keyCode, shift: shift) {
            scalar = latin
        }
        guard scalar.value >= 0x20, !(0xF700...0xF8FF).contains(scalar.value) else { return nil }
        return keysym(for: scalar)
    }

    static func keysym(for scalar: UnicodeScalar) -> UInt32 {
        // Latin-1 keysyms equal their code points; the rest use the Unicode range.
        let value = scalar.value
        return (0x20...0x7E).contains(value) || (0xA0...0xFF).contains(value) ? value : 0x0100_0000 | value
    }

    private static func isComposedScript(_ scalar: UnicodeScalar) -> Bool {
        (0x1100...0x11FF).contains(scalar.value) || scalar.value >= 0x2E80
    }

    /// The character the key types on the Mac's Latin keyboard layout.
    private static func latinScalar(keyCode: UInt16, shift: Bool) -> UnicodeScalar? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let layout = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var deadKeys: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let modifiers = shift ? UInt32(shiftKey >> 8) & 0xFF : 0
        let status = layout.withUnsafeBytes { bytes -> OSStatus in
            guard let base = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else {
                return OSStatus(paramErr)
            }
            return UCKeyTranslate(base, keyCode, UInt16(kUCKeyActionDown), modifiers,
                                  UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                  &deadKeys, characters.count, &length, &characters)
        }
        guard status == noErr, length > 0, characters[0] >= 0x20 else { return nil }
        return UnicodeScalar(characters[0])
    }
}
