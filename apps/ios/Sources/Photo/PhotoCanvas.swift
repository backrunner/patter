import SwiftUI

/// Zoom the image and its controls together. The image view's bounds stay in
/// pixels even when the surrounding SwiftUI view rotates or changes size.
struct PhotoCanvas: UIViewRepresentable {
    let image: CGImage
    let lines: [PhotoLine]
    var hideLabels: Bool
    let select: (PhotoLine) -> Void

    func makeUIView(context: Context) -> ZoomView { ZoomView(image: image) }
    func updateUIView(_ view: ZoomView, context: Context) {
        view.select = select
        view.setLines(hideLabels ? [] : lines)
    }

    final class ZoomView: UIScrollView, UIScrollViewDelegate {
        private final class LineOverlay: UIView {
            var activate: (() -> Void)?
            override func accessibilityActivate() -> Bool {
                guard let activate else { return false }
                activate()
                return true
            }
        }

        private let picture: UIImageView
        private var previousSize = CGSize.zero
        private var lines = [PhotoLine]()
        var select: ((PhotoLine) -> Void)?

        init(image: CGImage) {
            picture = UIImageView(image: UIImage(cgImage: image))
            super.init(frame: .zero)
            picture.backgroundColor = .white
            picture.isUserInteractionEnabled = true
            picture.accessibilityIgnoresInvertColors = true
            delegate = self
            addSubview(picture)
            contentInsetAdjustmentBehavior = .never
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
            tap.numberOfTapsRequired = 2
            picture.addGestureRecognizer(tap)
            // The first tap of a zoom gesture can land on a translated line.
            // Resolve that gesture before presenting the single-line sheet.
            let inspect = UITapGestureRecognizer(target: self, action: #selector(singleTap))
            inspect.require(toFail: tap)
            picture.addGestureRecognizer(inspect)
        }
        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        /// Draw the full, upright document without scroll position, device
        /// scale, control chrome or the source file's location metadata.
        func renderedImage() -> UIImage {
            let size = picture.bounds.size
            let format = UIGraphicsImageRendererFormat()
            format.opaque = true
            format.preferredRange = .standard
            format.scale = min(1, 3_072 / max(size.width, size.height))
            picture.layoutIfNeeded()
            return UIGraphicsImageRenderer(size: size, format: format).image { context in
                picture.layer.render(in: context.cgContext)
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let size = bounds.size
            guard size.width > 0, size.height > 0 else { return }
            if size != previousSize {
                previousSize = size
                let scale = min(size.width / picture.bounds.width, size.height / picture.bounds.height)
                minimumZoomScale = scale
                maximumZoomScale = max(scale * 7, 1)
                zoomScale = scale
                contentSize = picture.frame.size
            }
            centerImage()
        }

        private func centerImage() {
            let x = max(0, (bounds.width - picture.frame.width) * 0.5)
            let y = max(0, (bounds.height - picture.frame.height) * 0.5)
            let insets = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
            if insets != contentInset { contentInset = insets }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

        @objc private func singleTap(_ gesture: UITapGestureRecognizer) {
            let point = gesture.location(in: picture)
            (picture.hitTest(point, with: nil) as? LineOverlay)?.activate?()
        }

        @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
            if zoomScale > minimumZoomScale * 1.01 { setZoomScale(minimumZoomScale, animated: true) }
            else {
                let point = gesture.location(in: picture)
                let scale = minimumZoomScale * 2.7
                let w = bounds.width / scale, h = bounds.height / scale
                zoom(to: CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h), animated: true)
            }
        }

        func setLines(_ values: [PhotoLine]) {
            guard lines != values else { return }
            lines = values
            picture.subviews.forEach { $0.removeFromSuperview() }
            for (i, line) in values.enumerated() {
                guard let rect = line.bounds else { continue }
                let frame = rect.applying(.init(scaleX: picture.bounds.width, y: picture.bounds.height))
                let unit = frame.height / CGFloat(max(1, line.rows))
                guard frame.width > 1, frame.height > 1 else { continue }
                let button = LineOverlay()
                button.isAccessibilityElement = true
                button.accessibilityTraits = .button
                button.frame = frame.insetBy(dx: -unit * 0.08, dy: -unit * 0.08)
                button.layer.cornerRadius = unit * 0.13
                button.clipsToBounds = true
                if line.result.isEmpty {
                    button.layer.borderWidth = max(1, unit * 0.055)
                    button.layer.borderColor = UIColor.systemTeal.cgColor
                    button.backgroundColor = UIColor.systemTeal.withAlphaComponent(0.08)
                } else {
                    button.backgroundColor = UIColor(red: 0.94, green: 0.99, blue: 0.97, alpha: 1)
                    let label = UILabel(frame: button.bounds.insetBy(dx: unit * 0.04, dy: 0))
                    label.text = line.result
                    label.textColor = UIColor(red: 0.02, green: 0.22, blue: 0.18, alpha: 1)
                    label.font = .systemFont(ofSize: unit * 0.86, weight: .semibold)
                    label.textAlignment = .center
                    label.adjustsFontSizeToFitWidth = true
                    label.minimumScaleFactor = 0.24
                    label.numberOfLines = max(1, line.rows)
                    label.lineBreakMode = .byCharWrapping
                    button.addSubview(label)
                }
                button.transform = CGAffineTransform(rotationAngle: line.degrees * .pi / 180)
                button.accessibilityLabel = line.source
                button.accessibilityValue = line.result
                button.accessibilityIdentifier = "photo.line.\(i)"
                button.activate = { [weak self] in self?.select?(line) }
                picture.addSubview(button)
            }
        }
    }
}
