import PDFKit
import SwiftUI
import VisionKit

/// 写信时用相机加附件：拍一张照片，或把纸质文件扫成 PDF
struct CameraCapture: UIViewControllerRepresentable {
    enum Kind: String, Identifiable { case photo, document; var id: Self { self } }
    typealias Done = (_ data: Data, _ preview: UIImage?, _ name: String, _ type: String) -> Void

    let kind: Kind
    let done: Done
    @Environment(\.dismiss) private var dismiss

    static var stamp: String {
        Date().formatted(.verbatim("\(year: .defaultDigits)\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)", timeZone: .current, calendar: .current))
    }

    func makeCoordinator() -> Coordinator { Coordinator(done: done) { dismiss() } }
    func updateUIViewController(_: UIViewController, context _: Context) {}

    func makeUIViewController(context: Context) -> UIViewController {
        switch kind {
        case .photo:
            let camera = UIImagePickerController()
            camera.sourceType = .camera
            camera.delegate = context.coordinator
            return camera
        case .document:
            let scanner = VNDocumentCameraViewController()
            scanner.delegate = context.coordinator
            return scanner
        }
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate, @preconcurrency VNDocumentCameraViewControllerDelegate {
        let done: Done
        let dismiss: () -> Void
        init(done: @escaping Done, dismiss: @escaping () -> Void) { (self.done, self.dismiss) = (done, dismiss) }

        func imagePickerController(_: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.85) {
                done(data, image.preparingThumbnail(of: CGSize(width: 120, height: 120)), "IMG-\(CameraCapture.stamp).jpg", "image/jpeg")
            }
            dismiss()
        }
        func imagePickerControllerDidCancel(_: UIImagePickerController) { dismiss() }

        func documentCameraViewController(_: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            if let data = Self.pdf(from: (0..<scan.pageCount).map(scan.imageOfPage)) {
                done(data, scan.imageOfPage(at: 0).preparingThumbnail(of: CGSize(width: 120, height: 120)), "Scan-\(CameraCapture.stamp).pdf", "application/pdf")
            }
            dismiss()
        }
        func documentCameraViewControllerDidCancel(_: VNDocumentCameraViewController) { dismiss() }
        func documentCameraViewController(_: VNDocumentCameraViewController, didFailWithError _: any Error) { dismiss() }

        /// 每页压成 JPEG 再放进 PDF：直接放原图的话几页就超过附件上限
        static func pdf(from pages: [UIImage]) -> Data? {
            let document = PDFDocument()
            for (i, image) in pages.enumerated() {
                let longest = max(image.size.width, image.size.height)
                let scale = min(1, 2200 / max(longest, 1))
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let small = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.7) { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
                if let compact = UIImage(data: small), let page = PDFPage(image: compact) { document.insert(page, at: i) }
            }
            return document.pageCount > 0 ? document.dataRepresentation() : nil
        }
    }
}
