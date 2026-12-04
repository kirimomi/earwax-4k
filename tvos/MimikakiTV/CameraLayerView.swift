import CoreGraphics
import QuartzCore
import SwiftUI
import UIKit

/// Direct CALayer renderer for ultra-low-latency CGImage display on tvOS.
final class CameraLayerUIView: UIView {
    private let imageLayer = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.backgroundColor = UIColor.black.cgColor
        imageLayer.actions = [
            "contents": NSNull(),
            "transform": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
        ]
        layer.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.bounds = bounds
        imageLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    func render(image: CGImage?, degrees: Double, mirror: Bool, zoom: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        // Base scale 1.5x is treated as 1.0x in the UI so the circular camera feed fills the TV nicely
        let effectiveZoom = zoom * 1.5
        let rad = CGFloat(degrees * .pi / 180.0)
        var t = CATransform3DIdentity
        t = CATransform3DScale(t, mirror ? -effectiveZoom : effectiveZoom, effectiveZoom, 1.0)
        t = CATransform3DRotate(t, rad, 0, 0, 1)
        imageLayer.transform = t
        CATransaction.commit()
    }
}

struct CameraLayerView: UIViewRepresentable {
    let image: CGImage?
    let degrees: Double
    let mirror: Bool
    let zoom: CGFloat

    func makeUIView(context: Context) -> CameraLayerUIView {
        CameraLayerUIView(frame: .zero)
    }

    func updateUIView(_ uiView: CameraLayerUIView, context: Context) {
        uiView.render(image: image, degrees: degrees, mirror: mirror, zoom: zoom)
    }
}
