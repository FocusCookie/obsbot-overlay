import AVFoundation
import AppKit
import ObsbotKit

/// Live preview of the OBSBOT stream. Runs only while the overlay is visible.
final class CameraPreview: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum State: Equatable { case off, starting, running, denied, unavailable(String) }

    let session = AVCaptureSession()
    private(set) lazy var layer: AVCaptureVideoPreviewLayer = {
        let l = AVCaptureVideoPreviewLayer(session: session)
        l.videoGravity = .resizeAspectFill
        return l
    }()
    var onState: ((State) -> Void)?
    var onPermissionAnswered: (() -> Void)?
    private(set) var isRequestingAccess = false
    private let queue = DispatchQueue(label: "obsbot.preview")
    private var wanted = false
    private var observers: [NSObjectProtocol] = []
    private let frameQueue = DispatchQueue(label: "obsbot.preview.frames")
    private var frames = 0
    private var startedAt = Date()

    private var grabNext = false
    private var latest: CIImage?

    /// The next frame from the stream (for focus checks), or nil after `timeout`.
    func grabFrame(timeout: TimeInterval = 1.0) -> CGImage? {
        frameQueue.sync { latest = nil; grabNext = true }
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let img = frameQueue.sync(execute: { latest }) {
                return CIContext().createCGImage(img, from: img.extent)
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }

    /// Frames delivered since the last start (read on any thread; approximate).
    var frameCount: Int { frameQueue.sync { frames } }

    override init() {
        super.init()
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] n in
            let err = n.userInfo?[AVCaptureSessionErrorKey] as? NSError
            Log.write("preview runtime error: \(err?.localizedDescription ?? "?")")
            self?.report(.unavailable("Preview error"))
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.didStartRunningNotification, object: session, queue: nil) { _ in
            Log.write("preview session didStartRunning")
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { n in
            Log.write("preview interrupted: \(n.userInfo ?? [:])")
        })
        // Counts frames so the log can prove a picture is arriving (cheap: frames are dropped at once).
        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: frameQueue)
        if session.canAddOutput(out) { session.addOutput(out) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        frames += 1
        if grabNext, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) {
            grabNext = false
            latest = CIImage(cvPixelBuffer: pb)
        }
        if frames == 1 {
            let dims = CMSampleBufferGetFormatDescription(sampleBuffer).map { CMVideoFormatDescriptionGetDimensions($0) }
            Log.write(String(format: "preview first frame after %.2f s (%dx%d)", Date().timeIntervalSince(startedAt),
                             dims?.width ?? 0, dims?.height ?? 0))
        }
    }

    static func findDevice() -> AVCaptureDevice? {
        let ds = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
        // Match the USB camera itself (uniqueID ends in VID/PID), not "OBSBOT Virtual Camera".
        return ds.devices.first { $0.uniqueID.lowercased().contains("3564feff") || $0.modelID.contains("VendorID_13668 ProductID_65279") }
            ?? ds.devices.first { $0.localizedName.contains("OBSBOT") && !$0.localizedName.contains("Virtual") }
    }

    func start() {
        wanted = true
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        Log.write("preview start requested; camera authorization = \(Self.name(status))")
        switch status {
        case .authorized: queue.async { self.startLocked() }
        case .notDetermined:
            report(.starting)
            isRequestingAccess = true
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { self.isRequestingAccess = false; self.onPermissionAnswered?() }
                Log.write("camera permission answered: \(ok) (status now \(Self.name(AVCaptureDevice.authorizationStatus(for: .video))))")
                if ok { self.queue.async { self.startLocked() } } else { self.report(.denied) }
            }
        default: report(.denied)
        }
    }

    static func name(_ s: AVAuthorizationStatus) -> String {
        switch s {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown(\(s.rawValue))"
        }
    }

    func stop(then done: (() -> Void)? = nil) {
        wanted = false
        queue.async {
            defer { if let done { DispatchQueue.main.async(execute: done) } }
            if self.session.isRunning {
                self.session.stopRunning()
                Log.write("preview stopped after \(self.frameCount) frames")
            }
            self.session.beginConfiguration()
            self.session.inputs.forEach { self.session.removeInput($0) }
            self.session.commitConfiguration()
            self.report(.off)
        }
    }

    private func startLocked() {
        guard wanted else { return }
        guard let dev = Self.findDevice() else {
            let all = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
            Log.write("preview: OBSBOT not found among \(all.map { "\($0.localizedName) [\($0.uniqueID)]" })")
            report(.unavailable("Camera not found for preview")); return
        }
        frameQueue.sync { frames = 0 }
        startedAt = Date()
        report(.starting)
        session.beginConfiguration()
        // No preset change: keep AVFoundation's default (.high), which is what call apps use too,
        // so a call that is already streaming is unlikely to see a format switch.
        session.inputs.forEach { session.removeInput($0) }
        do {
            let input = try AVCaptureDeviceInput(device: dev)
            if session.canAddInput(input) { session.addInput(input) }
        } catch {
            session.commitConfiguration()
            Log.write("preview input failed: \(error.localizedDescription)")
            report(.unavailable("Preview unavailable"))
            return
        }
        session.commitConfiguration()
        session.startRunning()
        DispatchQueue.main.async {
            if let c = self.layer.connection, c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = true   // selfie view, like FaceTime
            }
        }
        report(session.isRunning ? .running : .unavailable("Preview did not start"))
        Log.write("preview start on \(dev.localizedName) [\(dev.uniqueID)]: running=\(session.isRunning), inUseByAnotherApp=\(dev.isInUseByAnotherApplication)")
    }

    private func report(_ s: State) { DispatchQueue.main.async { self.onState?(s) } }
}
