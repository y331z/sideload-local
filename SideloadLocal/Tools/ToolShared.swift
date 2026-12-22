import SwiftUI
import AVFoundation
import Vision
import CoreImage

/// Copie, avec retour haptique. `secret` : reste sur cet iPhone et s'efface au bout d'une minute.
@MainActor
func copyText(_ text: String, secret: Bool = false) {
    if secret {
        UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
    } else {
        UIPasteboard.general.string = text
    }
    Haptics.success()
}

/// Bouton « Copier » qui confirme un instant.
struct CopyButton: View {
    let text: String
    var secret = false
    @State private var copied = false

    var body: some View {
        Button {
            copyText(text, secret: secret)
            copied = true
        } label: {
            Label(copied ? "Copié" : "Copier", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

// MARK: - QR codes

enum QRCode {
    /// Image nette, à agrandir sans lissage.
    static func image(_ text: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        // Marge blanche de 4 points : sans elle, beaucoup de lecteurs ne le voient pas.
        let area = output.extent.insetBy(dx: -4, dy: -4)
        let scaled = output.composited(over: CIImage(color: .white).cropped(to: area)).transformed(by: CGAffineTransform(scaleX: 16, y: 16))
        guard let image = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: image)
    }

    /// Premier code trouvé dans une photo.
    static func read(_ data: Data) async -> String? {
        await Task.detached(priority: .userInitiated) {
            let request = VNDetectBarcodesRequest()
            try? VNImageRequestHandler(data: data).perform([request])
            return request.results?.compactMap(\.payloadStringValue).first
        }.value
    }
}

/// Lecteur avec l'appareil photo : demande l'autorisation, puis appelle `found` à chaque nouveau code.
struct ScannerView: View {
    let found: (String) -> Void
    @State private var access = AVCaptureDevice.authorizationStatus(for: .video)

    var body: some View {
        Group {
            switch access {
            case .authorized:
                CameraPreview(found: found)
                    .overlay {
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .stroke(.white.opacity(0.9), lineWidth: 3)
                            .frame(width: 210, height: 210)
                            .accessibilityHidden(true)
                    }
            case .notDetermined:
                Color.black.task {
                    _ = await AVCaptureDevice.requestAccess(for: .video)
                    access = AVCaptureDevice.authorizationStatus(for: .video)
                }
            default:
                ContentUnavailableView {
                    Label("Appareil photo non autorisé", systemImage: "camera.fill")
                } description: {
                    Text("Autorise l'appareil photo pour Solo dans les réglages d'iOS, ou choisis une photo du code.")
                } actions: {
                    Button("Ouvrir les réglages") { NetworkMonitor.openAppSettings() }
                }
            }
        }
        .accessibilityLabel("Lecteur de codes")
    }
}

private struct CameraPreview: UIViewRepresentable {
    let found: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.preview.session = context.coordinator.session
        view.preview.videoGravity = .resizeAspectFill
        context.coordinator.start()
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) { context.coordinator.found = found }

    static func dismantleUIView(_ view: PreviewView, coordinator: Coordinator) { coordinator.stop() }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        let session = AVCaptureSession()
        /// Lu et changé sur le fil principal uniquement.
        var found: (String) -> Void
        private var last = ""
        private let queue = DispatchQueue(label: "local.solo.camera")

        init(found: @escaping (String) -> Void) { self.found = found }

        func start() {
            queue.async { [self] in
                guard session.inputs.isEmpty, let camera = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return }
                let output = AVCaptureMetadataOutput()
                session.beginConfiguration()
                session.addInput(input)
                if session.canAddOutput(output) {
                    session.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: .main)
                    let wanted: [AVMetadataObject.ObjectType] = [.qr, .aztec, .dataMatrix, .pdf417, .ean13, .ean8, .upce, .code128, .code39]
                    output.metadataObjectTypes = wanted.filter { output.availableMetadataObjectTypes.contains($0) }
                }
                session.commitConfiguration()
                session.startRunning()
            }
        }

        func stop() { queue.async { [self] in session.stopRunning() } }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard let text = objects.lazy.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first, text != last else { return }
            last = text
            found(text)
        }
    }
}
