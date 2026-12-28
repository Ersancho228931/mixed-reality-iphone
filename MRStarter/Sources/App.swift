import SwiftUI
import ARKit
import Vision

@main
struct MRTestApp: App {
    var body: some Scene {
        WindowGroup { MRScreen().ignoresSafeArea().statusBarHidden().persistentSystemOverlays(.hidden) }
    }
}

struct MRScreen: UIViewRepresentable {
    func makeUIView(context: Context) -> MRView { MRView() }
    func updateUIView(_ view: MRView, context: Context) {}
}

/// Shows the AR view once (phone) or twice side by side (headset).
final class MRView: UIView, ARSessionDelegate {
    override class var layerClass: AnyClass { CAReplicatorLayer.self }

    private let ar = ARSCNView()
    private let skeleton = CAShapeLayer()
    private let cursor = CAShapeLayer()
    private let menu = SCNNode()
    private var buttons: [SCNNode] = []
    private var things: [SCNNode] = []
    private var stereo = false
    private var menuPlaced = false
    private var held: SCNNode?
    private var heldDepth: Float = 0
    private var pinching = false
    private var busy = false
    private let visionQueue = DispatchQueue(label: "hands", qos: .userInteractive)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        addSubview(ar)
        ar.autoenablesDefaultLighting = true
        ar.session.delegate = self
        skeleton.strokeColor = UIColor.cyan.cgColor
        skeleton.lineWidth = 3
        skeleton.lineCap = .round
        skeleton.fillColor = nil
        cursor.lineWidth = 3
        cursor.strokeColor = UIColor.white.cgColor
        ar.layer.addSublayer(skeleton)
        ar.layer.addSublayer(cursor)
        buildMenu()
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        UIApplication.shared.isIdleTimerDisabled = true
        ar.session.run(ARWorldTrackingConfiguration())
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = stereo ? bounds.width / 2 : bounds.width
        ar.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        let copies = layer as! CAReplicatorLayer
        copies.instanceCount = stereo ? 2 : 1
        copies.instanceTransform = CATransform3DMakeTranslation(width, 0, 0)
    }

    // MARK: Menu

    private func card(_ title: String, size: CGSize, color: UIColor) -> SCNNode {
        let pixels = CGSize(width: size.width * 2000, height: size.height * 2000)
        let image = UIGraphicsImageRenderer(size: pixels).image { _ in
            let rect = CGRect(origin: .zero, size: pixels).insetBy(dx: 4, dy: 4)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: pixels.height * 0.25)
            color.setFill()
            path.fill()
            UIColor.white.withAlphaComponent(0.6).setStroke()
            path.lineWidth = 4
            path.stroke()
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: pixels.height * 0.36, weight: .bold),
                .foregroundColor: UIColor.white]
            let text = title as NSString
            let s = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: (pixels.width - s.width) / 2, y: (pixels.height - s.height) / 2),
                      withAttributes: attributes)
        }
        let plane = SCNPlane(width: size.width, height: size.height)
        plane.firstMaterial?.diffuse.contents = image
        plane.firstMaterial?.lightingModel = .constant
        plane.firstMaterial?.isDoubleSided = true
        return SCNNode(geometry: plane)
    }

    private func buildMenu() {
        let glass = UIColor(red: 0.1, green: 0.1, blue: 0.18, alpha: 0.85)
        let title = card("MIXED REALITY", size: CGSize(width: 0.42, height: 0.07), color: .systemIndigo)
        title.position = SCNVector3(0, 0.1, 0)
        menu.addChildNode(title)
        let items = ["Cube", "Ball", "Clear", "Headset"]
        for (i, name) in items.enumerated() {
            let button = card(name, size: CGSize(width: 0.1, height: 0.07), color: glass)
            button.name = name
            button.position = SCNVector3(Float(i) * 0.11 - 0.165, 0, 0)
            menu.addChildNode(button)
            buttons.append(button)
        }
        ar.scene.rootNode.addChildNode(menu)
        menu.isHidden = true
    }

    private func press(_ name: String) {
        if name == "Headset" {
            stereo.toggle()
            setNeedsLayout()
        } else if name == "Clear" {
            things.forEach { $0.removeFromParentNode() }
            things.removeAll()
        } else if let eye = ar.pointOfView {
            let shape: SCNGeometry = name == "Cube"
                ? SCNBox(width: 0.08, height: 0.08, length: 0.08, chamferRadius: 0.01)
                : SCNSphere(radius: 0.05)
            shape.firstMaterial?.diffuse.contents = UIColor(hue: .random(in: 0...1), saturation: 0.8, brightness: 1, alpha: 1)
            let node = SCNNode(geometry: shape)
            node.simdPosition = eye.simdWorldPosition + eye.simdWorldFront * 0.5 + SIMD3<Float>(0, -0.12, 0)
            ar.scene.rootNode.addChildNode(node)
            things.append(node)
        }
    }

    /// The button or object drawn under a screen point.
    private func target(at point: CGPoint) -> SCNNode? {
        ar.hitTest(point, options: nil).map(\.node).first { buttons.contains($0) || things.contains($0) }
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        var p = tap.location(in: self)
        if stereo { p.x = p.x.truncatingRemainder(dividingBy: bounds.width / 2) }
        if let name = target(at: p)?.name { press(name) }
    }

    // MARK: Tracking

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        if !menuPlaced, case .normal = frame.camera.trackingState, let eye = ar.pointOfView {
            let ahead = eye.simdWorldFront
            let flat = simd_normalize(SIMD3<Float>(ahead.x, 0, ahead.z))
            menu.simdPosition = eye.simdWorldPosition + flat * 0.6
            menu.eulerAngles.y = atan2(-flat.x, -flat.z)
            menu.isHidden = false
            menuPlaced = true
        }
        if busy { return }
        busy = true
        let image = frame.capturedImage
        let size = ar.bounds.size
        let transform = frame.displayTransform(for: .landscapeRight, viewportSize: size)
        visionQueue.async { [weak self] in
            let request = VNDetectHumanHandPoseRequest()
            request.maximumHandCount = 1
            try? VNImageRequestHandler(cvPixelBuffer: image, orientation: .up).perform([request])
            var points: [VNHumanHandPoseObservation.JointName: CGPoint] = [:]
            if let hand = request.results?.first, let all = try? hand.recognizedPoints(.all) {
                for (joint, p) in all where p.confidence > 0.3 {
                    let n = CGPoint(x: p.location.x, y: 1 - p.location.y).applying(transform)
                    points[joint] = CGPoint(x: n.x * size.width, y: n.y * size.height)
                }
            }
            DispatchQueue.main.async {
                self?.handle(points)
                self?.busy = false
            }
        }
    }

    private func handle(_ points: [VNHumanHandPoseObservation.JointName: CGPoint]) {
        let fingers: [[VNHumanHandPoseObservation.JointName]] = [
            [.wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip],
            [.wrist, .indexMCP, .indexPIP, .indexDIP, .indexTip],
            [.wrist, .middleMCP, .middlePIP, .middleDIP, .middleTip],
            [.wrist, .ringMCP, .ringPIP, .ringDIP, .ringTip],
            [.wrist, .littleMCP, .littlePIP, .littleDIP, .littleTip]]
        let bones = UIBezierPath()
        for finger in fingers {
            let line = finger.compactMap { points[$0] }
            guard let first = line.first else { continue }
            bones.move(to: first)
            line.dropFirst().forEach { bones.addLine(to: $0) }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        skeleton.path = bones.cgPath

        guard let thumb = points[.thumbTip], let index = points[.indexTip],
              let wrist = points[.wrist], let knuckle = points[.middleMCP] else {
            cursor.path = nil
            held = nil
            pinching = false
            return
        }
        let gap = hypot(thumb.x - index.x, thumb.y - index.y)
        let palm = max(hypot(wrist.x - knuckle.x, wrist.y - knuckle.y), 1)
        let now = gap / palm < (pinching ? 0.55 : 0.35)
        let p = CGPoint(x: (thumb.x + index.x) / 2, y: (thumb.y + index.y) / 2)
        cursor.path = UIBezierPath(ovalIn: CGRect(x: p.x - 12, y: p.y - 12, width: 24, height: 24)).cgPath
        cursor.fillColor = now ? UIColor.systemGreen.cgColor : UIColor.clear.cgColor

        if now && !pinching, let node = target(at: p) {
            if let name = node.name {
                press(name)
            } else {
                held = node
                heldDepth = ar.projectPoint(node.position).z
            }
        }
        if !now { held = nil }
        held?.position = ar.unprojectPoint(SCNVector3(Float(p.x), Float(p.y), heldDepth))
        pinching = now
    }
}
