import SwiftUI
import AVFoundation
import CoreImage.CIFilterBuiltins
import UIKit

// MARK: - QR image

enum QRCode {
    static func image(_ text: String, size: CGFloat = 600) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let out = filter.outputImage else { return nil }
        let scale = size / out.extent.width
        let scaled = out.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - Scanner

struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let c = ScannerController()
        c.onCode = onCode
        return c
    }
    func updateUIViewController(_ vc: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?
        private var done = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { ok ? self.setup() : self.showDenied() }
            }
        }

        private func setup() {
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { showDenied(); return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            preview = layer
            DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
        }

        private func showDenied() {
            let l = UILabel()
            l.text = "Camera access is off. Turn it on for Onyx TV in Settings to scan QR codes."
            l.textColor = .white
            l.numberOfLines = 0
            l.textAlignment = .center
            l.frame = view.bounds.insetBy(dx: 30, dy: 0)
            l.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(l)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if session.isRunning { session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !done, let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            done = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            session.stopRunning()
            onCode?(code)
        }
    }
}

/// Full-screen scanner with a frame and a cancel button. Accepts Lumen exports (Android or iPhone) and links.
struct QRScanSheet: View {
    let onCode: (String) -> Void
    @Environment(\.dismiss) var dismiss
    @State var error: String?
    @State var scannerID = UUID()

    var body: some View {
        ZStack {
            QRScannerView { code in
                if ProfileShare.parse(code) != nil || LumenShare.looksLikeExport(code) {
                    dismiss()
                    onCode(code)
                } else {
                    error = "That QR code isn't an Onyx TV profile."
                }
            }
            .id(scannerID)
            .ignoresSafeArea()
            RoundedRectangle(cornerRadius: 24).stroke(.white, lineWidth: 3).frame(width: 250, height: 250)
            VStack {
                HStack {
                    Button("Cancel") { dismiss() }.padding().foregroundStyle(.white)
                    Spacer()
                }
                Spacer()
                Text(error ?? "Point the camera at the QR code shown by Onyx TV on the other device (iPhone or Android).")
                    .multilineTextAlignment(.center).foregroundStyle(.white)
                    .padding().background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.bottom, 40).padding(.horizontal)
                if error != nil {
                    Button("Scan again") { error = nil; scannerID = UUID() }
                        .buttonStyle(.onyx).padding(.bottom, 30)
                }
            }
        }
    }
}

// MARK: - Share

/// Exports a profile in the Lumen format that both the iPhone and Android apps read.
struct ProfileShareView: View {
    let profile: Profile
    let secret: String
    @Environment(\.dismiss) var dismiss
    @State var exportPassword = ""
    @State var includeSecrets = true
    @State var text: String?
    @State var fileURL: URL?
    @State var working = false
    @State var error: String?

    private var protected: Bool { !exportPassword.isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                if profile.kind == .m3u {
                    Section {
                        Text("M3U profiles can't be opened by Onyx TV for Android. This link works between iPhones.")
                            .font(.footnote).foregroundStyle(.secondary)
                        let link = ProfileShare(profile: profile, password: nil).link
                        if let img = QRCode.image(link) { qr(img) }
                        ShareLink(item: link) { Label("Share link", systemImage: "square.and.arrow.up") }
                    }
                } else {
                    Section {
                        SecureField("Export password", text: $exportPassword)
                        Toggle(profile.kind == .stalker ? "Include device identity (MAC, serial, IDs)" : "Include username and password",
                               isOn: $includeSecrets)
                            .disabled(Managed.hidden(profile))
                            .disabled(!protected)
                    } header: { Text("Protect the export") } footer: {
                        Text(profile.kind == .stalker
                             ? "With a password, the export carries the full handshake set so the other device can log in as this profile. Without one, the other device gets the portal only and a new MAC. Onyx TV for Android and iPhone both open it."
                             : "With a password, the login details travel encrypted. Without one, the other device asks for them. Onyx TV for Android and iPhone both open it.")
                    }
                    Section {
                        Button { build() } label: {
                            HStack { Text(text == nil ? "Create export" : "Create again"); Spacer(); if working { ProgressView() } }
                        }
                        if let error { Text(error).foregroundStyle(.orange).font(.footnote) }
                    }
                    if let text {
                        Section {
                            if text.count < 2800, let img = QRCode.image(text) { qr(img) }
                            else { Text("Too long for a QR code. Share the file instead.").font(.footnote).foregroundStyle(.secondary) }
                            if let fileURL {
                                ShareLink(item: fileURL) { Label("Share file (\(fileURL.lastPathComponent))", systemImage: "square.and.arrow.up") }
                            }
                            Button { UIPasteboard.general.string = text } label: { Label("Copy export text", systemImage: "doc.on.doc") }
                        } footer: {
                            Text(protected ? "The other device will ask for the export password." : "Not password protected.")
                        }
                    }
                }
            }
            .navigationTitle("Share \(profile.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func qr(_ img: UIImage) -> some View {
        Image(uiImage: img).interpolation(.none).resizable().scaledToFit()
            .padding(14).background(.white, in: RoundedRectangle(cornerRadius: 16))
            .frame(maxWidth: 300).frame(maxWidth: .infinity)
    }

    private func build() {
        working = true
        error = nil
        let pw = exportPassword, include = protected && includeSecrets && !Managed.hidden(profile)
        let p = profile, sec = secret
        Task.detached(priority: .userInitiated) {
            do {
                guard let sp = LumenShare.shared(p, password: sec, includeSecrets: include) else { throw LumenShare.ShareError.unsupported("Can't export this profile.") }
                let out = try LumenShare.encode(LumenShare.makeBundle([sp]), passphrase: pw.isEmpty ? nil : pw)
                let safe = p.name.components(separatedBy: CharacterSet.alphanumerics.inverted).joined(separator: "-")
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe.isEmpty ? "profile" : safe).lumen")
                try out.write(to: url, atomically: true, encoding: .utf8)
                await MainActor.run { text = out; fileURL = url; working = false }
            } catch {
                await MainActor.run { self.error = error.localizedDescription; working = false }
            }
        }
    }
}
