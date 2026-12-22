import Cocoa
import QuickLookUI
import SceneKit

/// Shows an interactive 3D view in Quick Look and in the Finder preview pane.
final class PreviewViewController: NSViewController, QLPreviewingController {
    /// Large models need a lot of memory, so at most two load at the same time.
    private static let loadQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private var latestRequest = 0

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    }

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        latestRequest += 1
        let request = latestRequest
        Self.loadQueue.addOperation { [weak self] in
            // Skip this file if the user has already selected another one.
            guard DispatchQueue.main.sync(execute: { self?.latestRequest == request }) else {
                DispatchQueue.main.async { handler(CocoaError(.userCancelled)) }
                return
            }
            let result = Result { try ModelScene(url: url) }
            // If the model cannot be read, the image stored in the file is still useful.
            var fallback: CGImage?
            if case .failure = result, let package = try? ThreeMFPackage(url: url) {
                fallback = ThumbnailImage.embedded(in: package)
            }
            DispatchQueue.main.async {
                guard let self, self.latestRequest == request else { return handler(CocoaError(.userCancelled)) }
                switch result {
                case .success(let model):
                    self.show(ModelView(model: model))
                    handler(nil)
                case .failure(let error):
                    guard let fallback else { return handler(error) }
                    let imageView = NSImageView(image: NSImage(cgImage: fallback, size: .zero))
                    imageView.imageScaling = .scaleProportionallyUpOrDown
                    imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                    imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
                    self.show(imageView)
                    handler(nil)
                }
            }
        }
    }

    // MARK: - Dragging in Finder's preview pane

    // In the pane, macOS turns a drag into a file drag, which interrupts rotation. It leaves drags
    // to the preview only if the controller conforms to the protocol below and wantsBorder is false.
    // Apple's STL preview does the same. None of this is in the public headers. If a future macOS
    // version changes it, only rotation inside the pane is affected.

    private static let claimDrags: Void = {
        if let hidden = objc_getProtocol("QLPreviewingController_Private") {
            class_addProtocol(PreviewViewController.self, hidden)
        }
    }()

    override init(nibName: NSNib.Name?, bundle: Bundle?) {
        _ = Self.claimDrags
        super.init(nibName: nibName, bundle: bundle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc func wantsBorder() -> Bool { false }

    @objc(mustHandleDragAtLocation:)
    func mustHandleDrag(at location: CGPoint) -> Bool { true }

    private func show(_ content: NSView) {
        view.subviews.forEach { $0.removeFromSuperview() }
        content.frame = view.bounds
        content.autoresizingMask = [.width, .height]
        view.addSubview(content)
    }
}

/// Drag to rotate, scroll or pinch to zoom. The model stays fitted until the user moves the camera.
private final class ModelView: SCNView {
    private let model: ModelScene
    private var userMovedCamera = false

    init(model: ModelScene) {
        self.model = model
        super.init(frame: .zero, options: nil)
        scene = model.scene
        pointOfView = model.cameraNode
        antialiasingMode = .multisampling4X
        allowsCameraControl = true
        defaultCameraController.interactionMode = .orbitTurntable
        defaultCameraController.target = SCNVector3Zero
        // Show the Finder background behind the model, in light and dark mode.
        backgroundColor = .clear
        wantsLayer = true
        layer?.isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        if !userMovedCamera, bounds.height > 0 { model.fitCamera(aspect: Float(bounds.width / bounds.height)) }
    }

    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { userMovedCamera = true; super.mouseDown(with: event) }
    override func rightMouseDown(with event: NSEvent) { userMovedCamera = true; super.rightMouseDown(with: event) }

    /// SCNView moves the model on scroll. Slicers zoom, so this does not call super.
    override func scrollWheel(with event: NSEvent) {
        let step = event.hasPreciseScrollingDeltas ? 0.005 : 0.1
        zoom(by: exp(Float(event.scrollingDeltaY * step)))
    }

    override func magnify(with event: NSEvent) { zoom(by: 1 + Float(event.magnification)) }

    /// Moves the camera toward the point that it rotates around. A factor above 1 zooms in.
    private func zoom(by factor: Float) {
        guard factor > 0, factor != 1, let camera = pointOfView else { return }
        userMovedCamera = true
        defaultCameraController.stopInertia()
        let target = SIMD3<Float>(defaultCameraController.target)
        let offset = camera.simdWorldPosition - target
        let distance = simd_length(offset)
        guard distance > 0 else { return }
        let limited = min(max(distance / factor, model.radius * 0.1), model.radius * 15)
        camera.simdWorldPosition = target + offset * (limited / distance)
    }
}
