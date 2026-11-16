import AppKit
import CoreImage
import ObsbotKit

/// `--debug-focus-sweep <dir>`: proves on the device that manual focus changes the picture.
/// Opens the stream, steps the focus through its range, grabs a frame at each step, scores
/// sharpness (variance of a Laplacian over a downscaled grey image) and saves the frames.
enum FocusCheck {
    static func run(preview: CameraPreview, dir: URL, done: @escaping () -> Void) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        preview.start()
        DispatchQueue.global().async {
            Thread.sleep(forTimeInterval: 3)
            guard let dev = try? ObsbotDevice.findFirst() else { Log.write("focus sweep: no device"); done(); return }
            let wasAuto = (try? dev.focusAuto()) ?? true
            let wasValue = (try? dev.focus()) ?? 0
            func shot(_ name: String) {
                guard let img = preview.grabFrame(timeout: 2) else { Log.write("focus sweep \(name): no frame"); return }
                let score = sharpness(img)
                save(img, dir.appendingPathComponent("focus-\(name).jpg"))
                Log.write(String(format: "focus sweep %@: sharpness %.1f", name, score))
            }
            try? dev.setFocusAuto(true); Thread.sleep(forTimeInterval: 2.5); shot("auto-before")
            try? dev.setFocusAuto(false)
            for v in [0, 20, 40, 60, 80, 100] {
                try? dev.setFocus(v); Thread.sleep(forTimeInterval: 1.5)
                shot(String(format: "manual-%03d", v))
            }
            try? dev.setFocusAuto(true); Thread.sleep(forTimeInterval: 3); shot("auto-after")
            Log.write("focus sweep: auto now reads \((try? dev.focusAuto()).map { "\($0)" } ?? "?")")
            // put back what the user had
            try? dev.setFocusAuto(wasAuto)
            if !wasAuto { try? dev.setFocus(wasValue) }
            preview.stop()
            DispatchQueue.main.async(execute: done)
        }
    }

    static func sharpness(_ img: CGImage) -> Double {
        let w = 640, h = 360
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0, sum2 = 0.0, n = 0.0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                let lap = 4 * Double(px[i]) - Double(px[i - 1]) - Double(px[i + 1]) - Double(px[i - w]) - Double(px[i + w])
                sum += lap; sum2 += lap * lap; n += 1
            }
        }
        let mean = sum / n
        return sum2 / n - mean * mean
    }

    static func save(_ img: CGImage, _ url: URL) {
        let rep = NSBitmapImageRep(cgImage: img)
        if let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7]) { try? data.write(to: url) }
    }
}
