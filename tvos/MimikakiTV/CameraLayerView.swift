import CoreGraphics
import QuartzCore
import SwiftUI
import UIKit

/// Direct CALayer renderer for ultra-low-latency CGImage display on tvOS.
/// Bypasses SwiftUI view diffing so frames are pushed straight to CoreAnimation.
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
        applyTransform(degrees: degrees, mirror: mirror, zoom: zoom)
        CATransaction.commit()
    }

    func updateTransform(degrees: Double, mirror: Bool, zoom: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyTransform(degrees: degrees, mirror: mirror, zoom: zoom)
        CATransaction.commit()
    }

    private func applyTransform(degrees: Double, mirror: Bool, zoom: CGFloat) {
        // Base scale 1.5x is treated as 1.0x in the UI so the circular camera feed fills the TV nicely
        let effectiveZoom = zoom * 1.5
        let rad = CGFloat(degrees * .pi / 180.0)
        var t = CATransform3DIdentity
        t = CATransform3DScale(t, mirror ? -effectiveZoom : effectiveZoom, effectiveZoom, 1.0)
        t = CATransform3DRotate(t, rad, 0, 0, 1)
        imageLayer.transform = t
    }
}

struct CameraLayerView: UIViewRepresentable {
    let onReady: (CameraLayerUIView) -> Void

    func makeUIView(context: Context) -> CameraLayerUIView {
        let view = CameraLayerUIView(frame: .zero)
        onReady(view)
        return view
    }

    func updateUIView(_ uiView: CameraLayerUIView, context: Context) {
        // Intentionally empty: frames are pushed directly to CameraLayerUIView to avoid SwiftUI re-renders
    }
}
