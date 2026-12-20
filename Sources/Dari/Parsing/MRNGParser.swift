import Foundation

enum MRNGParserError: Error, LocalizedError {
    case fileNotFound
    case invalidXML
    case versionUnsupported(String)
    case wrongPassword
    case fullFileEncryptionFailed

    var errorDescription: String? {
        switch self {
        case .fileNotFound: return String(localized: "File not found")
        case .invalidXML: return String(localized: "This is not an mRemoteNG connections file (invalid XML).")
        case .versionUnsupported(let v): return String(localized: "Unsupported config version: \(v)")
        case .wrongPassword: return String(localized: "Wrong password or corrupted file")
        case .fullFileEncryptionFailed: return String(localized: "Failed to decrypt fully-encrypted file")
        }
    }
}

final class MRNGParser: NSObject {

    // MARK: - Public

    struct ParseResult {
        var nodes: [ConnectionNode]
        var params: MRNGEncryptionParams
        var confVersion: Double
        var needsPassword: Bool
    }

    static func parse(url: URL, password: String = "") throws -> ParseResult {
        let xmlData = try Data(contentsOf: url)
        return try parse(data: xmlData, password: password)
    }

    static func parse(data: Data, password: String = "") throws -> ParseResult {
        guard let document = try? XMLDocument(data: data, options: []) else {
            throw MRNGParserError.invalidXML
        }

        guard let root = document.rootElement(),
              (root.name == "Connections" || root.name?.hasSuffix(":Connections") == true ||
               root.name?.hasSuffix("Connections") == true) else {
            throw MRNGParserError.invalidXML
        }

        // Parse root attributes
        let confVersionString = root.attribute(forName: "ConfVersion")?.stringValue ?? "2.6"
        let confVersion = Double(confVersionString.replacingOccurrences(of: ",", with: ".")) ?? 2.6

        var params = MRNGEncryptionParams()
        params.engine         = root.attribute(forName: "EncryptionEngine")?.stringValue ?? "AES"
        params.blockCipherMode = root.attribute(forName: "BlockCipherMode")?.stringValue ?? "GCM"
        params.kdfIterations  = Int(root.attribute(forName: "KdfIterations")?.stringValue ?? "1000") ?? 1000

        // Verify protected sentinel
        let protectedValue = root.attribute(forName: "Protected")?.stringValue ?? ""
        var needsPassword = false

        if !protectedValue.isEmpty && confVersion > 1.3 {
            let authentic = MRNGCrypto.isAuthentic(
                protectedString: protectedValue,
                password: password,
                params: params
            )
            if !authentic {
                throw MRNGParserError.wrongPassword
            }
            needsPassword = MRNGCrypto.needsPassword(protectedString: protectedValue, params: params)
        }

        // Handle full-file encryption
        let fullFileEncryption = root.attribute(forName: "FullFileEncryption")?.stringValue == "True"
        if fullFileEncryption {
            let innerEncrypted = root.stringValue ?? ""
            guard !innerEncrypted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MRNGParserError.fullFileEncryptionFailed
            }
            do {
                let decryptedXML = try MRNGCrypto.decrypt(
                    innerEncrypted.trimmingCharacters(in: .whitespacesAndNewlines),
                    password: password,
                    params: params
                )
                root.setStringValue(decryptedXML, resolvingEntities: false)
                // Re-parse inner XML
                if let innerDoc = try? XMLDocument(xmlString: "<r>\(decryptedXML)</r>", options: []),
                   let innerRoot = innerDoc.rootElement() {
                    let nodes = try parseChildren(of: innerRoot, password: password, params: params)
                    return ParseResult(nodes: nodes, params: params, confVersion: confVersion, needsPassword: needsPassword)
                }
            } catch {
                throw MRNGParserError.fullFileEncryptionFailed
            }
        }

        // Parse connection tree
        let nodes = try parseChildren(of: root, password: password, params: params)
        return ParseResult(nodes: nodes, params: params, confVersion: confVersion, needsPassword: needsPassword)
    }

    // MARK: - Private

    private static func parseChildren(
        of element: XMLElement,
        password: String,
        params: MRNGEncryptionParams
    ) throws -> [ConnectionNode] {
        var result: [ConnectionNode] = []
        let children = element.elements(forName: "Node")

        for child in children {
            let node = try parseNode(element: child, password: password, params: params)
            result.append(node)
        }
        return result
    }

    private static func parseNode(
        element: XMLElement,
        password: String,
        params: MRNGEncryptionParams
    ) throws -> ConnectionNode {
        let typeAttr = element.attribute(forName: "Type")?.stringValue ?? "Connection"
        let isFolder = typeAttr == "Container"

        let node = ConnectionNode(
            id: element.attribute(forName: "Id")?.stringValue ?? UUID().uuidString,
            name: element.attribute(forName: "Name")?.stringValue ?? "Unnamed",
            isFolder: isFolder
        )

        node.description = element.attribute(forName: "Descr")?.stringValue ?? ""
        node.icon        = element.attribute(forName: "Icon")?.stringValue ?? "mRemoteNG"
        node.panel       = element.attribute(forName: "Panel")?.stringValue ?? "General"
        node.isExpanded  = boolAttr(element, "Expanded") ?? true
        node.isRootGroup = boolAttr(element, "IsRootGroup") ?? false

        // Connection fields
        node.hostname = element.attribute(forName: "Hostname")?.stringValue ?? ""
        node.username = element.attribute(forName: "Username")?.stringValue ?? ""
        node.domain   = element.attribute(forName: "Domain")?.stringValue ?? ""
        node.port     = intAttr(element, "Port") ?? 0
        node.favorite = boolAttr(element, "Favorite") ?? false

        // Protocol
        let protoStr = element.attribute(forName: "Protocol")?.stringValue ?? "RDP"
        node.protocol_ = MRNGProtocol(rawValue: protoStr) ?? .RDP
        // This app's own protocols are saved under one mRemoteNG knows.
        if let own = element.attribute(forName: "DariProtocol")?.stringValue, own == MRNGProtocol.Android.rawValue {
            node.protocol_ = .Android
        }
        if node.port == 0 { node.port = node.protocol_.defaultPort }

        // Decrypt password
        let encryptedPassword = element.attribute(forName: "Password")?.stringValue ?? ""
        if !encryptedPassword.isEmpty {
            node.password = (try? MRNGCrypto.decrypt(encryptedPassword, password: password, params: params)) ?? ""
        }

        // RDP settings
        node.colors            = RDPColors(rawValue: element.attribute(forName: "Colors")?.stringValue ?? "") ?? .Colors32Bit
        node.resolution        = RDPResolution(rawValue: element.attribute(forName: "Resolution")?.stringValue ?? "") ?? .FitToWindow
        node.automaticResize   = boolAttr(element, "AutomaticResize") ?? true
        node.displayWallpaper  = boolAttr(element, "DisplayWallpaper") ?? false
        node.displayThemes     = boolAttr(element, "DisplayThemes") ?? false
        node.enableFontSmoothing = boolAttr(element, "EnableFontSmoothing") ?? true
        node.enableDesktopComposition = boolAttr(element, "EnableDesktopComposition") ?? false
        node.cacheBitmaps      = boolAttr(element, "CacheBitmaps") ?? false
        node.connectToConsole  = boolAttr(element, "ConnectToConsole") ?? false
        node.useCredSsp        = boolAttr(element, "UseCredSsp") ?? true
        // This app's own attribute; mRemoteNG on Windows does not know it.
        node.rdpRemoteOS = RDPRemoteOS(rawValue: element.attribute(forName: "RDPRemoteOS")?.stringValue ?? "") ?? .Windows
        node.rdpAuthenticationLevel = element.attribute(forName: "RDPAuthenticationLevel")?.stringValue ?? "WarnAuth"
        node.loadBalanceInfo   = element.attribute(forName: "LoadBalanceInfo")?.stringValue ?? ""

        // RDP Redirection
        node.redirectDiskDrives = boolAttr(element, "RedirectDiskDrives") ?? false
        node.redirectPorts      = boolAttr(element, "RedirectPorts") ?? false
        node.redirectPrinters   = boolAttr(element, "RedirectPrinters") ?? false
        node.redirectClipboard  = boolAttr(element, "RedirectClipboard") ?? true
        node.redirectSmartCards = boolAttr(element, "RedirectSmartCards") ?? false
        node.redirectKeys       = boolAttr(element, "RedirectKeys") ?? false
        node.redirectSound      = RedirectSound(rawValue: element.attribute(forName: "RedirectSound")?.stringValue ?? "") ?? .BringToThisComputer

        // RDP Gateway
        node.rdGatewayUsageMethod = RDGatewayUsage(rawValue: element.attribute(forName: "RDGatewayUsageMethod")?.stringValue ?? "") ?? .Never
        node.rdGatewayHostname    = element.attribute(forName: "RDGatewayHostname")?.stringValue ?? ""
        node.rdGatewayUsername    = element.attribute(forName: "RDGatewayUsername")?.stringValue ?? ""
        node.rdGatewayDomain      = element.attribute(forName: "RDGatewayDomain")?.stringValue ?? ""
        let gwPass = element.attribute(forName: "RDGatewayPassword")?.stringValue ?? ""
        if !gwPass.isEmpty {
            node.rdGatewayPassword = (try? MRNGCrypto.decrypt(gwPass, password: password, params: params)) ?? ""
        }

        // VNC
        node.vncAuthMode  = element.attribute(forName: "VNCAuthMode")?.stringValue ?? "AuthVNC"
        node.vncViewOnly  = boolAttr(element, "VNCViewOnly") ?? false
        node.vncProxyType = element.attribute(forName: "VNCProxyType")?.stringValue ?? "ProxyNone"
        node.vncProxyIP   = element.attribute(forName: "VNCProxyIP")?.stringValue ?? ""
        node.vncProxyPort = intAttr(element, "VNCProxyPort") ?? 0
        node.vncCompression = VNCCompression(rawValue: element.attribute(forName: "VNCCompression")?.stringValue ?? "") ?? .CompNone
        node.vncEncoding = VNCEncoding(rawValue: element.attribute(forName: "VNCEncoding")?.stringValue ?? "") ?? .EncHextile
        node.vncColors = element.attribute(forName: "VNCColors")?.stringValue == "Col8Bit" ? .Col8Bit : .ColNormal
        // This app's own attributes; mRemoteNG on Windows does not know them.
        if node.vncColors == .ColNormal && boolAttr(element, "VNC16BitColor") == true {
            node.vncColors = .Col16Bit
        }
        node.vncImageQuality = VNCImageQuality(rawValue: element.attribute(forName: "VNCImageQuality")?.stringValue ?? "") ?? .High

        // Android (this app's own attributes)
        node.androidDeviceID = element.attribute(forName: "AndroidDeviceID")?.stringValue ?? ""
        node.androidMaxSize = max(0, intAttr(element, "AndroidMaxSize") ?? 0)
        node.androidBitRate = min(64, max(1, intAttr(element, "AndroidBitRate") ?? 8))
        node.androidVideoCodec = AndroidVideoCodec(rawValue: element.attribute(forName: "AndroidVideoCodec")?.stringValue ?? "") ?? .h264
        node.androidAudio = boolAttr(element, "AndroidAudio") ?? true
        node.androidScreenOff = boolAttr(element, "AndroidScreenOff") ?? false

        // SSH
        node.puttySession = element.attribute(forName: "PuttySession")?.stringValue ?? "Default Settings"
        node.sshOptions   = element.attribute(forName: "SSHOptions")?.stringValue ?? ""

        // Misc
        node.macAddress  = element.attribute(forName: "MacAddress")?.stringValue ?? ""
        node.userField   = element.attribute(forName: "UserField")?.stringValue ?? ""
        node.preExtApp   = element.attribute(forName: "PreExtApp")?.stringValue ?? ""
        node.postExtApp  = element.attribute(forName: "PostExtApp")?.stringValue ?? ""
        node.startProgram = element.attribute(forName: "StartProgram")?.stringValue ?? ""

        // Recurse children if folder
        if isFolder {
            node.children = try parseChildren(of: element, password: password, params: params)
            node.children.forEach { $0.parent = node }
        }

        return node
    }

    // MARK: - Attribute helpers

    private static func boolAttr(_ el: XMLElement, _ name: String) -> Bool? {
        guard let val = el.attribute(forName: name)?.stringValue else { return nil }
        return val.lowercased() == "true"
    }

    private static func intAttr(_ el: XMLElement, _ name: String) -> Int? {
        guard let val = el.attribute(forName: name)?.stringValue else { return nil }
        return Int(val)
    }
}
