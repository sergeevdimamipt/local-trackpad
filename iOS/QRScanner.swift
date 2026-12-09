import AVFoundation
import SwiftUI
import VisionKit

struct QRScanner: View {
    let onCode: (String) -> Void
    let onError: (String) -> Void

    @State private var cameraAuthorized = false
    @State private var permissionChecked = false
    @State private var didReportError = false

    var body: some View {
        Group {
            if permissionChecked && cameraAuthorized {
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    QRScannerController(onCode: onCode, onError: onError)
                } else {
                    Color.clear
                        .onAppear { reportError("Сканирование QR-кодов недоступно на этом устройстве.") }
                }
            } else if permissionChecked {
                Color.clear
                    .onAppear { reportError("Нет доступа к камере. Разрешите доступ в настройках устройства.") }
            } else {
                ProgressView()
            }
        }
        .task {
            await checkCameraPermission()
        }
    }

    @MainActor
    private func checkCameraPermission() async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            cameraAuthorized = true
        case .notDetermined:
            cameraAuthorized = await AVCaptureDevice.requestAccess(for: .video)
        default:
            cameraAuthorized = false
        }
        permissionChecked = true
    }

    private func reportError(_ message: String) {
        guard !didReportError else { return }
        didReportError = true
        onError(message)
    }
}

private struct QRScannerController: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCode: onCode, onError: onError)
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        do {
            try scanner.startScanning()
        } catch {
            context.coordinator.report(error.localizedDescription)
        }
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onCode: (String) -> Void
        private let onError: (String) -> Void
        private var didFinish = false

        init(onCode: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
            self.onCode = onCode
            self.onError = onError
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !didFinish,
                  let code = addedItems.compactMap({ item -> String? in
                      guard case let .barcode(barcode) = item else { return nil }
                      return barcode.payloadStringValue
                  }).first
            else { return }
            didFinish = true
            dataScanner.stopScanning()
            onCode(code)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            report(error.localizedDescription)
        }

        func report(_ message: String) {
            guard !didFinish else { return }
            didFinish = true
            onError(message)
        }
    }
}
