import AppKit
import CoreImage
import SwiftUI

/// A phone that pairing found: where it is and what it is called.
struct AndroidPairingResult {
    var host: String
    var port: Int
    /// The phone's mDNS guid; empty for a phone switched to Wi-Fi over USB.
    var deviceID: String
    var model: String?
}

/// Pairs a phone with this Mac's adb, the way Android Studio does:
/// - QR code: the phone scans a code naming a pairing service and password,
///   then advertises that service over mDNS; adb finds it and pairs.
/// - Pairing code: the address and six digits the phone shows.
/// - USB: for Android 10 and earlier, which has no Wireless debugging, adb over
///   USB switches the phone to listen on Wi-Fi (adb tcpip 5555).
final class AndroidPairingModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case working(String)
        case failed(String)
    }

    @Published var phase: Phase = .idle
    @Published var usbDevices: [ADB.Device] = []
    @Published private(set) var qrImage: NSImage?

    var onPaired: ((AndroidPairingResult) -> Void)?

    private let serviceName = "dari-" + AndroidPairingModel.random(8, from: "abcdefghijkmnpqrstuvwxyz23456789")
    private let password = AndroidPairingModel.random(10, from: "0123456789")
    private let queue = DispatchQueue(label: "io.github.venomi.dari.android.pairing")
    private var generation = 0      // bumped to stop the current background work
    private var busy = false        // a pairing is in progress

    init() {
        qrImage = Self.qrCode("WIFI:T:ADB;S:\(serviceName);P:\(password);;")
    }

    private static func random(_ count: Int, from characters: String) -> String {
        String((0..<count).map { _ in characters.randomElement()! })
    }

    private static func qrCode(_ text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    func stop() {
        generation += 1
    }

    private func isCurrent(_ token: Int) -> Bool {
        DispatchQueue.main.sync { token == generation }
    }

    private func report(_ phase: Phase, token: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, token == self.generation else { return }
            self.phase = phase
        }
    }

    // MARK: - QR code

    /// Watches for the phone to start the pairing service the QR code names.
    func watchForQRScan() {
        generation += 1
        let token = generation
        phase = .working(String(localized: "Waiting for the phone to scan the code…"))
        queue.async { [weak self] in
            guard let self else { return }
            do {
                try ADB.startServer()
                while self.isCurrent(token) {
                    if let service = try ADB.services().first(where: { $0.isPairing && $0.instance == self.serviceName }) {
                        self.pair(address: service.address, code: self.password, token: token)
                        return
                    }
                    Thread.sleep(forTimeInterval: 1)
                }
            } catch {
                self.report(.failed(error.localizedDescription), token: token)
            }
        }
    }

    // MARK: - Pairing code

    func pair(address: String, code: String) {
        let address = address.trimmingCharacters(in: .whitespaces)
        let code = code.filter(\.isNumber)
        guard ADB.splitAddress(address) != nil else {
            phase = .failed(String(localized: "Enter the IP address and port the phone shows, for example 192.168.0.12:37099."))
            return
        }
        guard code.count == 6 else {
            phase = .failed(String(localized: "Enter the six-digit code the phone shows."))
            return
        }
        generation += 1
        let token = generation
        phase = .working(String(localized: "Pairing…"))
        queue.async { [weak self] in
            self?.pair(address: address, code: code, token: token)
        }
    }

    /// On the pairing queue.
    private func pair(address: String, code: String, token: Int) {
        do {
            try ADB.startServer()
            report(.working(String(localized: "Pairing…")), token: token)
            let guid = try ADB.pair(address: address, code: code)
            report(.working(String(localized: "Paired. Connecting…")), token: token)
            let pairedHost = ADB.splitAddress(address)?.0 ?? ""
            let result = try findConnection(guid: guid, pairedHost: pairedHost, token: token)
            DispatchQueue.main.async { [weak self] in
                guard let self, token == self.generation else { return }
                self.phase = .idle
                self.onPaired?(result)
            }
        } catch {
            report(.failed(error.localizedDescription), token: token)
        }
    }

    /// After pairing, the phone advertises the service to connect to under its guid.
    private func findConnection(guid: String, pairedHost: String, token: Int) throws -> AndroidPairingResult {
        let deadline = Date().addingTimeInterval(15)
        var tried: Set<String> = []
        while Date() < deadline, isCurrent(token) {
            let services = (try? ADB.services()) ?? []
            let service = services.first { $0.isConnect && !guid.isEmpty && $0.instance == guid }
                ?? services.first { $0.isConnect && $0.host == pairedHost }
            // adb connects to paired phones it discovers by itself; otherwise ask it.
            if let service, !tried.contains(service.address) {
                tried.insert(service.address)
                _ = try? ADB.connect(service.address)
            }
            if let device = try ADB.devices().first(where: {
                $0.state == "device" && ((!guid.isEmpty && $0.serial.hasPrefix(guid)) || $0.serial == service?.address)
            }) {
                let model = device.model ?? ADB.model(serial: device.serial)
                return AndroidPairingResult(host: service?.host ?? pairedHost, port: service?.port ?? 5555,
                                            deviceID: service?.instance ?? guid, model: model)
            }
            Thread.sleep(forTimeInterval: 1)
        }
        // Paired, but not seen yet: the guid still finds it when connecting.
        guard !guid.isEmpty else { throw ADB.Failure.failed(String(localized: "Paired, but the phone could not be reached.")) }
        return AndroidPairingResult(host: pairedHost, port: 5555, deviceID: guid, model: nil)
    }

    // MARK: - USB

    func refreshUSBDevices() {
        generation += 1
        let token = generation
        phase = .idle
        queue.async { [weak self] in
            do {
                try ADB.startServer()
                let devices = try ADB.devices().filter(\.isUSB)
                DispatchQueue.main.async {
                    guard let self, token == self.generation else { return }
                    self.usbDevices = devices
                }
            } catch {
                self?.report(.failed(error.localizedDescription), token: token)
            }
        }
    }

    func switchToWiFi(_ device: ADB.Device) {
        guard device.state == "device" else {
            phase = .failed(device.state == "unauthorized"
                ? String(localized: "Unlock the phone and accept \"Allow USB debugging\", then refresh.")
                : String(localized: "The phone is not ready (\(device.state)). Reconnect the cable and refresh."))
            return
        }
        generation += 1
        let token = generation
        phase = .working(String(localized: "Switching the phone to Wi-Fi…"))
        queue.async { [weak self] in
            guard let self else { return }
            do {
                guard let ip = ADB.wifiAddress(serial: device.serial) else {
                    throw ADB.Failure.failed(String(localized: "The phone's Wi-Fi address was not found. Is it connected to Wi-Fi?"))
                }
                let model = device.model ?? ADB.model(serial: device.serial)
                let result = try ADB.run(["-s", device.serial, "tcpip", "5555"], timeout: 15)
                guard result.ok else { throw ADB.Failure.failed(result.message) }
                Thread.sleep(forTimeInterval: 2)   // adbd restarts on the phone
                let address = ADB.address(ip, 5555)
                var connected = false
                for _ in 0..<5 where !connected {
                    connected = (try? ADB.connect(address))?.output.contains("connected to") == true
                    if !connected { Thread.sleep(forTimeInterval: 1) }
                }
                guard connected else {
                    throw ADB.Failure.failed(String(localized: "The phone did not answer on Wi-Fi at \(address)."))
                }
                let paired = AndroidPairingResult(host: ip, port: 5555, deviceID: "", model: model)
                DispatchQueue.main.async {
                    guard token == self.generation else { return }
                    self.phase = .idle
                    self.onPaired?(paired)
                }
            } catch {
                self.report(.failed(error.localizedDescription), token: token)
            }
        }
    }
}

struct AndroidPairingView: View {
    enum Method: Hashable { case qr, code, usb }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = AndroidPairingModel()
    @State private var method: Method = .qr
    @State private var address = ""
    @State private var code = ""
    let onPaired: (AndroidPairingResult) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text("Pair Android Phone")
                .font(.headline)
                .padding(.vertical, 12)
            Divider()

            VStack(alignment: .leading, spacing: 14) {
                Picker(selection: $method) {
                    Text("QR Code").tag(Method.qr)
                    Text("Pairing Code").tag(Method.code)
                    Text("USB (Android 10 and Earlier)").tag(Method.usb)
                } label: {
                    EmptyView()
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                switch method {
                case .qr: qrPane
                case .code: codePane
                case .usb: usbPane
                }

                statusView
                Spacer(minLength: 0)
            }
            .padding(20)

            Divider()
            HStack {
                Text("Phone and Mac must be on the same network.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 520)
        .onAppear {
            model.onPaired = { result in
                onPaired(result)
                dismiss()
            }
            model.watchForQRScan()
        }
        .onDisappear { model.stop() }
        .onChange(of: method) { newMethod in
            switch newMethod {
            case .qr: model.watchForQRScan()
            case .code: model.stop(); model.phase = .idle
            case .usb: model.refreshUSBDevices()
            }
        }
    }

    private var qrPane: some View {
        HStack(alignment: .top, spacing: 18) {
            if let image = model.qrImage {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 200, height: 200)
                    .padding(8)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("On the phone (Android 11 or later):")
                    .font(.callout.bold())
                Text("1. Settings ▸ Developer options ▸ Wireless debugging: turn it on.")
                Text("2. Tap \"Pair device with QR code\" and scan this code.")
                Text("Developer options appear after tapping \"Build number\" in Settings ▸ About phone seven times.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var codePane: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("On the phone: Settings ▸ Developer options ▸ Wireless debugging ▸ \"Pair device with pairing code\". Enter what it shows:")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("IP Address & Port", text: $address, prompt: Text(verbatim: "192.168.0.12:37099"))
                TextField("Pairing Code", text: $code, prompt: Text(verbatim: "123456"))
            }
            HStack {
                Spacer()
                Button("Pair") { model.pair(address: address, code: code) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking)
            }
        }
    }

    private var usbPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Connect the phone with a USB cable and turn on Settings ▸ Developer options ▸ USB debugging. Dari makes the phone listen on Wi-Fi; afterwards the cable can be removed. The phone stops listening when it restarts.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("USB Devices").font(.callout.bold())
                Spacer()
                Button {
                    model.refreshUSBDevices()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            if model.usbDevices.isEmpty {
                Text("No phone is connected by USB.")
                    .foregroundColor(.secondary)
                    .font(.callout)
            } else {
                ForEach(model.usbDevices, id: \.serial) { device in
                    HStack {
                        Image(systemName: "cable.connector")
                        Text(device.model ?? device.serial)
                        if device.state != "device" {
                            Text(verbatim: "(\(device.state))").foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("Use over Wi-Fi") { model.switchToWiFi(device) }
                            .disabled(isWorking)
                    }
                }
            }
        }
    }

    private var isWorking: Bool {
        if case .working = model.phase { return true }
        return false
    }

    @ViewBuilder private var statusView: some View {
        switch model.phase {
        case .idle:
            EmptyView()
        case .working(let text):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(text).foregroundColor(.secondary)
            }
        case .failed(let text):
            VStack(alignment: .leading, spacing: 8) {
                Label(text, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if method == .qr {
                    Button("Try Again") { model.watchForQRScan() }
                }
            }
        }
    }
}
