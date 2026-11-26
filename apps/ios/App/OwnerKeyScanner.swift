import AVFoundation
import SwiftUI
import VisionKit

@MainActor
struct OwnerKeyScanner: View {
    let accept: (String) async throws -> Void
    let useFile: () -> Void
    @Environment(\.dismiss) private var dismiss

    private enum Phase {
        case checking, scanning, authorizing, failed(String)
    }
    @State private var phase: Phase = .checking

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                switch phase {
                case .checking:
                    ProgressView("正在准备相机")
                case .scanning:
                    Text("将制卡时生成的遥控钥匙二维码对准镜头。")
                    ScannerPreview(onCode: { code in
                        phase = .authorizing
                        Task {
                            do { try await accept(code) }
                            catch { phase = .failed(error.localizedDescription) }
                        }
                    }, unavailable: {
                        phase = .failed("相机暂不可用。可以从文件导入，或再试一次。")
                    })
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                case .authorizing:
                    ProgressView("正在核对这台鸭子的钥匙")
                case .failed(let reason):
                    Text(reason).multilineTextAlignment(.center)
                    Button("重新扫描") { Task { await prepare() } }.buttonStyle(.borderedProminent)
                }
            }
            .padding()
            .navigationTitle("扫描遥控钥匙")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                if case .authorizing = phase { EmptyView() }
                else { Button("从文件导入", action: useFile).padding() }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.disabled(authorizing)
                }
            }
        }
        .interactiveDismissDisabled(authorizing)
        .task { await prepare() }
    }

    private var authorizing: Bool {
        if case .authorizing = phase { return true }
        return false
    }

    private func prepare() async {
        phase = .checking
        guard DataScannerViewController.isSupported else {
            phase = .failed("此设备无法扫描二维码，可以从文件导入遥控钥匙。")
            return
        }
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        guard !Task.isCancelled else { return }
        guard allowed, DataScannerViewController.isAvailable else {
            phase = .failed("相机不可用。可以从文件导入，或在 iPhone 设置中允许鸭控台使用相机。")
            return
        }
        phase = .scanning
    }
}

private struct ScannerPreview: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let unavailable: () -> Void

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let preview: ScannerPreview
        var finished = false
        init(_ preview: ScannerPreview) { self.preview = preview }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !finished else { return }
            for case .barcode(let barcode) in added {
                guard let code = barcode.payloadStringValue else { continue }
                finished = true
                scanner.stopScanning()
                preview.onCode(code)
                return
            }
        }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            guard !finished else { return }
            finished = true
            preview.unavailable()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
            isHighFrameRateTrackingEnabled: false, isHighlightingEnabled: true)
        let coordinator = context.coordinator
        scanner.delegate = coordinator
        Task { @MainActor in
            guard !coordinator.finished else { return }
            do { try scanner.startScanning() }
            catch {
                guard !coordinator.finished else { return }
                coordinator.finished = true
                coordinator.preview.unavailable()
            }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        coordinator.finished = true
        scanner.delegate = nil
        scanner.stopScanning()
    }
}
