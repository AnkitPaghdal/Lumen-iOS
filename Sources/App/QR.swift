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
            l.text = "Camera access is off. Turn it on for Lumen in Settings to scan QR codes."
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

/// Full-screen scanner with a frame and a cancel button.
struct QRScanSheet: View {
    let onResult: (ProfileShare) -> Void
    @Environment(\.dismiss) var dismiss
    @State var error: String?
    @State var scannerID = UUID()

    var body: some View {
        ZStack {
            QRScannerView { code in
                if let share = ProfileShare.parse(code) {
                    dismiss()
                    onResult(share)
                } else {
                    error = "That QR code isn't a Lumen profile."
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
                Text(error ?? "Point the camera at the QR code shown in Lumen on the other device.")
                    .multilineTextAlignment(.center).foregroundStyle(.white)
                    .padding().background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.bottom, 40).padding(.horizontal)
                if error != nil {
                    Button("Scan again") { error = nil; scannerID = UUID() }
                        .buttonStyle(.borderedProminent).padding(.bottom, 30)
                }
            }
        }
    }
}

// MARK: - Share

/// Shows a profile as a QR code and a link another Lumen can import.
struct ProfileShareView: View {
    let profile: Profile
    let secret: String
    @Environment(\.dismiss) var dismiss
    @State var includeSecret = true

    private var link: String {
        ProfileShare(profile: profile, password: includeSecret && profile.kind == .xtream ? secret : nil).link
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    if let img = QRCode.image(link) {
                        Image(uiImage: img).interpolation(.none).resizable().scaledToFit()
                            .padding(14).background(.white, in: RoundedRectangle(cornerRadius: 16))
                            .frame(maxWidth: 320)
                    }
                    Text("Scan this in Lumen on another device: Profiles → + → Scan QR code.")
                        .font(.footnote).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    if profile.kind == .xtream {
                        Toggle("Include password", isOn: $includeSecret)
                    }
                    if profile.kind == .stalker {
                        Text("Includes the portal and the device identity (MAC \(profile.mac)). The other device can keep this identity or make a new one. Many providers allow only one device per MAC at a time.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ShareLink(item: link) { Label("Share link", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderedProminent)
                    Button { UIPasteboard.general.string = link } label: { Label("Copy link", systemImage: "doc.on.doc") }
                }
                .padding()
            }
            .navigationTitle("Share \(profile.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
