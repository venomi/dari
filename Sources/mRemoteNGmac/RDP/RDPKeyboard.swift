import Carbon

/// Keyboard settings shared by every RDP session.
enum RDPKeyboard {
    /// When on, Caps Lock sends the Korean Han/Eng key instead of toggling Caps Lock.
    static let capsLockHangulKey = "RDPCapsLockSendsHangul"

    /// On by default when the Mac types Korean, where Caps Lock is the usual
    /// Han/Eng key.
    static var capsLockSendsHangulDefault: Bool { macHasKoreanInputSource }

    static var capsLockSendsHangul: Bool {
        UserDefaults.standard.object(forKey: capsLockHangulKey) as? Bool ?? capsLockSendsHangulDefault
    }

    /// Scancode for Han/Eng. With the Korean layout the server is told about
    /// (keyboard type 8, subtype 3) that is right Alt; elsewhere the 103-key
    /// Han/Eng scancode, which does nothing instead of opening a menu.
    static var hangulScancode: UInt32 {
        remoteLayout == 0x0412 ? 0x138 : 0x72
    }

    /// Windows keyboard layout (KLID) to request: Korean when a Korean input
    /// source is enabled on this Mac, otherwise 0 (server default). Korean text is
    /// composed by the remote Windows IME, which needs a Korean layout.
    static var remoteLayout: UInt32 {
        macHasKoreanInputSource ? 0x0412 : 0
    }

    private static var macHasKoreanInputSource: Bool {
        let filter = [kTISPropertyInputSourceCategory as String:
                          kTISCategoryKeyboardInputSource as String] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue()
                as? [TISInputSource] else { return false }
        return list.contains { source in
            guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages)
            else { return false }
            let languages = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue() as? [String]
            return languages?.first == "ko"
        }
    }
}
