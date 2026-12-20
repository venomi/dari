import Foundation

final class MRNGSerializer {

    /// Produces an mRemoteNG connections file with full-file encryption: the node
    /// tree is one encrypted value, so hostnames and usernames are not readable either.
    static func serialize(
        nodes: [ConnectionNode],
        params: MRNGEncryptionParams,
        password: String,
        confVersion: Double = 2.6
    ) throws -> Data {
        let doc = XMLDocument(kind: .document)
        doc.version = "1.0"
        doc.characterEncoding = "utf-8"

        let root = XMLElement(name: "Connections")
        let protected = try MRNGCrypto.generateProtected(password: password, params: params)

        for (name, value) in [
            ("Name", "Connections"),
            ("Export", "False"),
            ("EncryptionEngine", params.engine),
            ("BlockCipherMode", params.blockCipherMode),
            ("KdfIterations", String(params.kdfIterations)),
            ("FullFileEncryption", "True"),
            ("Protected", protected),
            ("ConfVersion", String(format: "%.1f", confVersion))
        ] {
            root.addAttribute(attr(name, value))
        }

        doc.setRootElement(root)

        // Same layout as mRemoteNG: the root's inner XML, encrypted as one value.
        // Elements carry no text, so any line break or tab left in the markup sits in
        // an attribute value, where a parser would otherwise fold it into a space.
        let inner = try nodes
            .map { try serializeNode($0, password: password, params: params).xmlString }
            .joined()
            .replacingOccurrences(of: "\r", with: "&#13;")
            .replacingOccurrences(of: "\n", with: "&#10;")
            .replacingOccurrences(of: "\t", with: "&#9;")
        root.stringValue = try MRNGCrypto.encrypt(inner, password: password, params: params)

        return doc.xmlData(options: [.nodePrettyPrint])
    }

    private static func serializeNode(
        _ node: ConnectionNode,
        password: String,
        params: MRNGEncryptionParams
    ) throws -> XMLElement {
        let el = XMLElement(name: "Node")

        el.addAttribute(attr("Type", node.isFolder ? "Container" : "Connection"))
        el.addAttribute(attr("Name", node.name))
        el.addAttribute(attr("Id", node.id))
        el.addAttribute(attr("Descr", node.description))
        el.addAttribute(attr("Icon", node.icon))
        el.addAttribute(attr("Panel", node.panel))

        if node.isFolder {
            el.addAttribute(attr("Expanded", node.isExpanded ? "True" : "False"))
            for child in node.children {
                el.addChild(try serializeNode(child, password: password, params: params))
            }
            return el
        }

        // Connection attributes
        el.addAttribute(attr("Hostname", node.hostname))
        el.addAttribute(attr("Protocol", node.protocol_.fileValue))
        el.addAttribute(attr("Port", String(node.port)))
        el.addAttribute(attr("Username", node.username))
        el.addAttribute(attr("Domain", node.domain))
        el.addAttribute(attr("ConnectToConsole", node.connectToConsole ? "True" : "False"))
        el.addAttribute(attr("UseCredSsp", node.useCredSsp ? "True" : "False"))
        // This app's own attribute; only written when it differs from the default.
        if node.rdpRemoteOS != .Windows {
            el.addAttribute(attr("RDPRemoteOS", node.rdpRemoteOS.rawValue))
        }
        if node.protocol_ == .Android {
            el.addAttribute(attr("DariProtocol", node.protocol_.rawValue))
            el.addAttribute(attr("AndroidDeviceID", node.androidDeviceID))
            el.addAttribute(attr("AndroidMaxSize", String(node.androidMaxSize)))
            el.addAttribute(attr("AndroidBitRate", String(node.androidBitRate)))
            el.addAttribute(attr("AndroidVideoCodec", node.androidVideoCodec.rawValue))
            el.addAttribute(attr("AndroidAudio", node.androidAudio ? "True" : "False"))
            el.addAttribute(attr("AndroidScreenOff", node.androidScreenOff ? "True" : "False"))
        }
        el.addAttribute(attr("Favorite", node.favorite ? "True" : "False"))
        el.addAttribute(attr("PuttySession", node.puttySession))
        el.addAttribute(attr("SSHOptions", node.sshOptions))
        el.addAttribute(attr("MacAddress", node.macAddress))
        el.addAttribute(attr("UserField", node.userField))
        el.addAttribute(attr("PreExtApp", node.preExtApp))
        el.addAttribute(attr("PostExtApp", node.postExtApp))
        el.addAttribute(attr("StartProgram", node.startProgram))

        // Password encryption
        if !node.password.isEmpty {
            el.addAttribute(attr("Password", try MRNGCrypto.encrypt(node.password, password: password, params: params)))
        } else {
            el.addAttribute(attr("Password", ""))
        }

        // RDP display
        el.addAttribute(attr("Colors", node.colors.rawValue))
        el.addAttribute(attr("Resolution", node.resolution.rawValue))
        el.addAttribute(attr("AutomaticResize", node.automaticResize ? "True" : "False"))
        el.addAttribute(attr("DisplayWallpaper", node.displayWallpaper ? "True" : "False"))
        el.addAttribute(attr("DisplayThemes", node.displayThemes ? "True" : "False"))
        el.addAttribute(attr("EnableFontSmoothing", node.enableFontSmoothing ? "True" : "False"))
        el.addAttribute(attr("EnableDesktopComposition", node.enableDesktopComposition ? "True" : "False"))
        el.addAttribute(attr("CacheBitmaps", node.cacheBitmaps ? "True" : "False"))
        el.addAttribute(attr("RDPAuthenticationLevel", node.rdpAuthenticationLevel))
        el.addAttribute(attr("LoadBalanceInfo", node.loadBalanceInfo))

        // RDP redirection
        el.addAttribute(attr("RedirectDiskDrives", node.redirectDiskDrives ? "True" : "False"))
        el.addAttribute(attr("RedirectPorts", node.redirectPorts ? "True" : "False"))
        el.addAttribute(attr("RedirectPrinters", node.redirectPrinters ? "True" : "False"))
        el.addAttribute(attr("RedirectClipboard", node.redirectClipboard ? "True" : "False"))
        el.addAttribute(attr("RedirectSmartCards", node.redirectSmartCards ? "True" : "False"))
        el.addAttribute(attr("RedirectKeys", node.redirectKeys ? "True" : "False"))
        el.addAttribute(attr("RedirectSound", node.redirectSound.rawValue))

        // RDP Gateway
        el.addAttribute(attr("RDGatewayUsageMethod", node.rdGatewayUsageMethod.rawValue))
        el.addAttribute(attr("RDGatewayHostname", node.rdGatewayHostname))
        el.addAttribute(attr("RDGatewayUsername", node.rdGatewayUsername))
        el.addAttribute(attr("RDGatewayDomain", node.rdGatewayDomain))
        el.addAttribute(attr("RDGatewayUseConnectionCredentials", "No"))
        if !node.rdGatewayPassword.isEmpty {
            el.addAttribute(attr("RDGatewayPassword", try MRNGCrypto.encrypt(node.rdGatewayPassword, password: password, params: params)))
        } else {
            el.addAttribute(attr("RDGatewayPassword", ""))
        }

        // VNC
        el.addAttribute(attr("VNCAuthMode", node.vncAuthMode))
        el.addAttribute(attr("VNCViewOnly", node.vncViewOnly ? "True" : "False"))
        el.addAttribute(attr("VNCProxyType", node.vncProxyType))
        el.addAttribute(attr("VNCProxyIP", node.vncProxyIP))
        el.addAttribute(attr("VNCProxyPort", String(node.vncProxyPort)))
        el.addAttribute(attr("VNCCompression", node.vncCompression.rawValue))
        el.addAttribute(attr("VNCEncoding", node.vncEncoding.rawValue))
        el.addAttribute(attr("VNCColors", node.vncColors.fileValue))
        // This app's own attributes; only written when they differ from the default.
        if node.vncColors == .Col16Bit {
            el.addAttribute(attr("VNC16BitColor", "True"))
        }
        if node.vncImageQuality != .High {
            el.addAttribute(attr("VNCImageQuality", node.vncImageQuality.rawValue))
        }
        el.addAttribute(attr("VNCSmartSizeMode", "SmartSNo"))

        // Inherit* all False
        for name in inheritAttributes {
            el.addAttribute(attr(name, "False"))
        }

        return el
    }

    private static func attr(_ name: String, _ value: String) -> XMLNode {
        XMLNode.attribute(withName: name, stringValue: value) as! XMLNode
    }

    private static let inheritAttributes = [
        "InheritCacheBitmaps","InheritColors","InheritDescription","InheritDisplayThemes",
        "InheritDisplayWallpaper","InheritDomain","InheritIcon","InheritPanel","InheritPassword",
        "InheritPort","InheritProtocol","InheritPuttySession","InheritUsername",
        "InheritRedirectDiskDrives","InheritRedirectKeys","InheritRedirectPorts",
        "InheritRedirectPrinters","InheritRedirectSmartCards","InheritRedirectSound",
        "InheritSoundQuality","InheritResolution","InheritAutomaticResize","InheritUseConsoleSession",
        "InheritUseCredSsp","InheritRenderingEngine","InheritICAEncryptionStrength",
        "InheritRDPAuthenticationLevel","InheritLoadBalanceInfo","InheritPreExtApp",
        "InheritPostExtApp","InheritMacAddress","InheritUserField","InheritExtApp",
        "InheritVNCCompression","InheritVNCEncoding","InheritVNCAuthMode","InheritVNCProxyType",
        "InheritVNCProxyIP","InheritVNCProxyPort","InheritVNCProxyUsername","InheritVNCProxyPassword",
        "InheritVNCColors","InheritVNCSmartSizeMode","InheritVNCViewOnly",
        "InheritRDGatewayUsageMethod","InheritRDGatewayHostname",
        "InheritRDGatewayUseConnectionCredentials","InheritRDGatewayUsername",
        "InheritRDGatewayPassword","InheritRDGatewayDomain","InheritFavorite"
    ]
}
