import Foundation
import AVFoundation
import Vision

/// One recognised line of text. `y` is the vertical centre (0 = bottom, 1 = top), `height` the relative text height,
/// `rect` the line's normalised box. `boxFor` gives the box of a substring of `text` (for redaction).
public struct TextLine {
    public let text: String
    public let y: Double
    public let height: Double
    public let rect: CGRect
    /// OCR confidence 0…1. Naming uses > 0.4; redaction also covers fainter text.
    public let confidence: Float
    let boxFor: ((Range<String.Index>) -> CGRect?)?
    public init(text: String, y: Double, height: Double, rect: CGRect = .zero, confidence: Float = 1,
                boxFor: ((Range<String.Index>) -> CGRect?)? = nil) {
        self.text = text; self.y = y; self.height = height; self.rect = rect; self.confidence = confidence; self.boxFor = boxFor
    }
}

/// On-device OCR (Apple Vision). Nothing leaves the Mac.
public enum TextRecognizer {
    /// Set by the app to its own executable: OCR then runs in a short-lived copy of it (`--ocr <file>`), so the
    /// memory Vision keeps after a run (models, image buffers; 150+ MB) is returned to the system when it exits.
    nonisolated(unsafe) public static var helperExecutable: URL?

    /// Images are read directly; for a video, a frame near the start is read.
    public static func lines(of url: URL) -> [TextLine] {
        guard let helper = helperExecutable else { return inProcessLines(of: url) }
        let p = Process()
        p.executableURL = helper
        p.arguments = [helperFlag, url.path]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return inProcessLines(of: url) } // no helper available: still work, just with more memory
        let killer = DispatchWorkItem { p.terminate() } // a hung OCR must not block renaming forever
        DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile() // read before waiting, or a full pipe deadlocks
        p.waitUntilExit()
        killer.cancel()
        guard p.terminationStatus == 0, let wire = try? JSONDecoder().decode([WireLine].self, from: data) else { return [] }
        return wire.map(\.line)
    }

    static let helperFlag = "--ocr"

    /// Call first thing in `main`: if this process was started as the OCR helper, print the lines as JSON and exit.
    public static func runHelperIfRequested(_ args: [String]) {
        guard args.count == 3, args[1] == helperFlag else { return }
        let wire = inProcessLines(of: URL(fileURLWithPath: args[2])).map(WireLine.init)
        FileHandle.standardOutput.write((try? JSONEncoder().encode(wire)) ?? Data("[]".utf8))
        exit(0)
    }

    /// OCR in this process. Keeps Vision's memory; the app itself uses `lines(of:)`, which goes through the helper.
    public static func inProcessLines(of url: URL) -> [TextLine] {
        if FileNamer.isVideo(url) {
            guard let frame = frame(of: url) else { return [] }
            return recognize(VNImageRequestHandler(cgImage: frame))
        }
        return recognize(VNImageRequestHandler(url: url))
    }

    /// A `TextLine` as JSON. `boxFor` is a closure, so the boxes of sensitive substrings are computed up front
    /// (UTF-16 offsets into `text`); redaction asks for exactly those ranges.
    struct WireLine: Codable {
        struct Box: Codable { let location: Int, length: Int, rect: CGRect }
        let text: String, y: Double, height: Double, rect: CGRect, confidence: Float, boxes: [Box]

        init(_ l: TextLine) {
            text = l.text; y = l.y; height = l.height; rect = l.rect; confidence = l.confidence
            boxes = SensitiveDetector.matches(in: l.text).compactMap { m in
                guard let r = l.boxFor?(m.range) else { return nil }
                let ns = NSRange(m.range, in: l.text)
                return Box(location: ns.location, length: ns.length, rect: r)
            }
        }

        var line: TextLine {
            let text = self.text, boxes = self.boxes
            return TextLine(text: text, y: y, height: height, rect: rect, confidence: confidence, boxFor: { range in
                let ns = NSRange(range, in: text)
                return boxes.first { $0.location == ns.location && $0.length == ns.length }?.rect
            })
        }
    }

    private static func recognize(_ handler: VNImageRequestHandler) -> [TextLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false // URLs and names are not dictionary words
        request.automaticallyDetectsLanguage = true
        do { try handler.perform([request]) } catch { return [] }
        return (request.results ?? []).compactMap { o in
            guard let c = o.topCandidates(1).first, c.confidence > 0.1 else { return nil }
            // Ranges must be taken on c.string itself, so `text` is exactly that string.
            return TextLine(text: c.string, y: o.boundingBox.midY, height: o.boundingBox.height, rect: o.boundingBox,
                            confidence: c.confidence, boxFor: { range in (try? c.boundingBox(for: range))?.boundingBox })
        }
    }

    /// A frame one second in (or the middle of a shorter clip). Blocks; call it off the main thread.
    static func frame(of url: URL) -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        return blocking {
            let seconds = (try? await asset.load(.duration).seconds) ?? 0
            let t = CMTime(seconds: seconds.isFinite && seconds > 0 ? min(1, seconds / 2) : 0, preferredTimescale: 600)
            return try? await generator.image(at: t).image
        }
    }

    /// Runs an async job to completion from synchronous code.
    private static func blocking<T>(_ job: @escaping () async -> T?) -> T? {
        let box = ResultBox(), done = DispatchSemaphore(value: 0)
        Task.detached { box.value = await job(); done.signal() }
        done.wait()
        return box.value as? T
    }

    /// The most prominent line: the largest text. Can be an ad on busy pages, so it is only a fallback.
    public static func headline(from lines: [TextLine]) -> String? {
        lines.filter { $0.text.count >= 4 }.max { $0.height < $1.height }?.text
    }
}

private final class ResultBox: @unchecked Sendable { var value: Any? }
