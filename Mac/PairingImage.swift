import CoreImage
import CoreImage.CIFilterBuiltins

enum PairingImage {
    static func render(_ code: PairingCode) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let extent = output.extent.insetBy(dx: -4, dy: -4)
        let padded = output.composited(over: CIImage(color: .white)).cropped(to: extent)
        let scaled = padded.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }
}
