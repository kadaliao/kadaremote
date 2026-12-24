@preconcurrency import AVFoundation
import KadaClientKit
import KadaCore
import SwiftUI

struct AddDeviceView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var camera = AVCaptureDevice.authorizationStatus(for: .video)

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    scanner.frame(height: 260).frame(maxWidth: .infinity).listRowInsets(EdgeInsets()).listRowBackground(Color.black)
                } footer: { Text("在 Mac 上打开 KadaRemote，扫描“本机”页里的二维码。") }
                Section {
                    TextField("地址或名称，例如 100.64.0.2 或 mac-mini", text: $address)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).submitLabel(.done).onSubmit(addManually)
                        .accessibilityIdentifier("address")
                    Button("添加", action: addManually).disabled(!AppModel.canAdd(address)).accessibilityIdentifier("addManually")
                } header: { Text("手动输入") } footer: { Text("可以填 Tailscale 的 IP 或设备名，也可以填局域网 IP。端口不是 \(String(Wire.defaultPort)) 时写成 地址:端口。") }
            }
            .navigationTitle("添加电脑").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }

    @ViewBuilder private var scanner: some View {
        switch camera {
        case .authorized: QRScanner { text in
            guard let url = URL(string: text), app.open(url) else { return false }
            dismiss()
            return true
        }
        case .notDetermined:
            Button { Task { _ = await AVCaptureDevice.requestAccess(for: .video); camera = AVCaptureDevice.authorizationStatus(for: .video) } } label: {
                ButtonLabel(title: "扫描二维码", symbol: "qrcode.viewfinder").font(.headline)
            }
            .buttonStyle(.borderedProminent)
        default: Text("没有相机权限。可以在系统设置里打开，或者在下面手动输入地址。").font(.subheadline).foregroundStyle(.white.opacity(0.8)).multilineTextAlignment(.center).padding()
        }
    }

    private func addManually() { if app.add(address) { dismiss() } }
}

/// Camera preview that reports QR codes until one is accepted.
private struct QRScanner: UIViewRepresentable {
    let found: @MainActor (String) -> Bool

    func makeUIView(context: Context) -> Preview { Preview(found: found) }
    func updateUIView(_ view: Preview, context: Context) {}
    static func dismantleUIView(_ view: Preview, coordinator: ()) { view.stop() }

    final class Preview: UIView, AVCaptureMetadataOutputObjectsDelegate {
        private nonisolated(unsafe) let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "kada.camera")
        private let found: @MainActor (String) -> Bool
        private var accepted = false
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        init(found: @escaping @MainActor (String) -> Bool) {
            self.found = found
            super.init(frame: .zero)
            let layer = layer as! AVCaptureVideoPreviewLayer
            layer.session = session
            layer.videoGravity = .resizeAspectFill
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            queue.async { [session] in session.startRunning() }
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        func stop() { queue.async { [session] in session.stopRunning() } }

        nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue
            MainActor.assumeIsolated { if let text, !accepted { accepted = found(text) } }
        }
    }
}
