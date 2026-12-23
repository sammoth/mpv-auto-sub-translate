// On-screen text recognition for auto-sub-translate, using Apple's Vision framework.
// Compiled on first use by ocr.lua. Everything runs on this Mac; nothing is uploaded.
//
// Decodes the video with ffmpeg at `fps * substeps` frames per second and recognises text in
// every `substeps`-th frame. Where the text changed between two of those, the frames in
// between are recognised too, so cue times are precise without reading every frame.
//
// Output (JSON lines, ordered by time; coordinates 0..1 from the top left):
//   {"t":12.5,"l":[["text",confidence,x,y,width,height],...]}
//   {"done":true,"duration":652.4,"language":"ko"}
import CoreText
import CoreVideo
import Foundation
import NaturalLanguage
import Vision

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

func die(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

var options: [String: String] = [:]
var argi = 1
while argi + 1 < CommandLine.arguments.count {
    options[String(CommandLine.arguments[argi].dropFirst(2))] = CommandLine.arguments[argi + 1]
    argi += 2
}
guard let input = options["input"], let outPath = options["out"],
      let width = Int(options["width"] ?? ""), let height = Int(options["height"] ?? ""),
      width > 0, height > 0, width % 2 == 0, height % 2 == 0
else { die("usage: vision-ocr --input FILE --out FILE --width W --height H [--map 0:0] [--fps 2] [--substeps 4] [--langs ko-KR,en-US] [--ffmpeg PATH] [--start S] [--length S]") }
let fps = Double(options["fps"] ?? "2") ?? 2
let substeps = max(1, Int(options["substeps"] ?? "4") ?? 4)
let rate = fps * Double(substeps)
let start = Double(options["start"] ?? "0") ?? 0

// MARK: recognition

struct Line { let text: String; let conf: Float; let x, y, w, h: Double }

let supported = Set((try? VNRecognizeTextRequest().supportedRecognitionLanguages()) ?? [])
/// Requested languages: exact tags, or every supported variant of a bare code ("zh").
let languages: [String] = (options["langs"] ?? "").split(separator: ",").map(String.init).flatMap { l in
    supported.contains(l) ? [l] : supported.filter { $0.hasPrefix(l + "-") }.sorted()
}

func attempt(_ handler: VNImageRequestHandler) throws -> VNRecognizeTextRequest {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    if languages.isEmpty { request.automaticallyDetectsLanguage = true } else { request.recognitionLanguages = languages }
    try handler.perform([request])
    return request
}

/// Run `body` while no other helper process does the same.
func exclusively<T>(_ body: () -> T) -> T {
    let lock = open(NSTemporaryDirectory() + "auto-sub-translate-ocr.lock", O_CREAT | O_RDWR, 0o600)
    if lock >= 0 { flock(lock, LOCK_EX) }
    defer { if lock >= 0 { close(lock) } }
    return body()
}

// The first time a kind of script is read, the system prepares a model for it, which takes
// 10-25 seconds and fails if several processes do it at once. So failures are retried in turn.
func perform(_ handler: () -> VNImageRequestHandler) -> VNRecognizeTextRequest {
    if let request = try? attempt(handler()) { return request }
    return exclusively {
        for n in 1...8 {
            do { return try attempt(handler()) } catch {
                if n == 8 { die("text recognition failed: \(error)") }
                Thread.sleep(forTimeInterval: 0.25 * Double(n))
            }
        }
        fatalError()
    }
}

/// Have all models prepared, one process at a time, by reading a word in each kind of script.
/// Real frames can't be left to do this: clutter gets tried as any script, in all processes at once.
func warmUp() {
    let context = CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    let font = CTFontCreateUIFontForLanguage(.system, 48, nil)!
    let words = ["Subtitles", "자막입니다", "字幕です", "这是字幕", "Субтитры", "الترجمة", "คำบรรยาย", "उपशीर्षक", "Phụ đề"]
    for (i, word) in words.enumerated() {
        let text = NSAttributedString(string: word, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)])
        context.textPosition = CGPoint(x: 100, y: 650 - 72 * i)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
    }
    let image = context.makeImage()!
    exclusively {
        for n in 1...8 {
            if (try? attempt(VNImageRequestHandler(cgImage: image))) != nil { return }
            Thread.sleep(forTimeInterval: 0.25 * Double(n))
        }
        // still failing: the first real frame reports the error
    }
}

func recognise(_ frame: CVPixelBuffer) -> [Line] {
    let request = perform { VNImageRequestHandler(cvPixelBuffer: frame) }
    return (request.results ?? []).compactMap { r in
        guard let c = r.topCandidates(1).first else { return nil }
        let b = r.boundingBox
        return Line(text: c.string, conf: c.confidence, x: b.minX, y: 1 - b.maxY, w: b.width, h: b.height)
    }
}

/// True if each reasonably sure line has a counterpart with the same text and place in the other set.
func sameText(_ a: [Line], _ b: [Line]) -> Bool {
    func covered(_ p: [Line], _ q: [Line]) -> Bool {
        p.allSatisfy { l in
            l.conf < 0.4 || l.text.count < 2 || q.contains { abs($0.y - l.y) < 0.03 && abs($0.x - l.x) < 0.03 && $0.text == l.text }
        }
    }
    return covered(a, b) && covered(b, a)
}

warmUp()

// MARK: decoding

setpriority(PRIO_PROCESS, 0, 10) // don't compete with playback; ffmpeg inherits this
let ffmpeg = Process()
let ffmpegPath = options["ffmpeg"] ?? "ffmpeg"
ffmpeg.executableURL = URL(fileURLWithPath: ffmpegPath.contains("/") ? ffmpegPath : "/usr/bin/env")
var args = ffmpegPath.contains("/") ? [] : [ffmpegPath]
args += ["-nostdin", "-hide_banner", "-loglevel", "error"]
if let hw = options["hwaccel"] { args += ["-hwaccel", hw] }
if start > 0 { args += ["-ss", String(start)] }
args += ["-i", input]
if let length = options["length"] { args += ["-t", length] }
// round=up: output frame n is what is on screen at exactly n / rate
args += ["-map", options["map"] ?? "0:v:0", "-an", "-sn", "-dn",
         "-vf", "fps=\(rate):start_time=0:round=up,scale=\(width):\(height),format=nv12", "-f", "rawvideo", "-"]
ffmpeg.arguments = args
let pipe = Pipe(), errors = Pipe()
ffmpeg.standardOutput = pipe
ffmpeg.standardError = errors
do { try ffmpeg.run() } catch { die("could not run ffmpeg (\(ffmpegPath)); set ffmpeg_path") }
var errorText = Data()
let errorsRead = DispatchSemaphore(value: 0)
DispatchQueue.global().async {
    errorText = errors.fileHandleForReading.readDataToEndOfFile()
    errorsRead.signal()
}
let fd = pipe.fileHandleForReading.fileDescriptor

func readFully(_ p: UnsafeMutableRawPointer, _ n: Int) -> Bool {
    var got = 0
    while got < n {
        let r = read(fd, p + got, n - got)
        if r < 0 && errno == EINTR { continue }
        if r <= 0 { return false }
        got += r
    }
    return true
}

func readFrame() -> CVPixelBuffer? {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
    guard let buf = made else { die("out of memory") }
    CVPixelBufferLockBaseAddress(buf, [])
    defer { CVPixelBufferUnlockBaseAddress(buf, []) }
    for (plane, rows) in [(0, height), (1, height / 2)] {
        let base = CVPixelBufferGetBaseAddressOfPlane(buf, plane)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buf, plane)
        for row in 0..<rows where !readFully(base + row * stride, width) { return nil }
    }
    return buf
}

// MARK: output

guard FileManager.default.createFile(atPath: outPath, contents: nil), let out = FileHandle(forWritingAtPath: outPath)
else { die("cannot write \(outPath)") }

func r4(_ v: Double) -> Double { (v * 10000).rounded() / 10000 }
func emit(_ object: Any) {
    var data = try! JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    data.append(10)
    out.write(data)
}

var seen: [String: (count: Int, centred: Bool)] = [:] // text -> samples it was read in
var frameIndex = 0
var previous: (lines: [Line], tail: [CVPixelBuffer])? = nil // last main sample and the frames after it
var recognised = 0

func emitSample(_ index: Int, _ lines: [Line]) {
    emit(["t": r4(start + Double(index) / rate),
          "l": lines.map { [$0.text, r4(Double($0.conf)), r4($0.x), r4($0.y), r4($0.w), r4($0.h)] as [Any] }])
    for l in lines where l.conf >= 0.4 {
        seen[l.text, default: (0, abs(l.x + l.w / 2 - 0.5) < 0.1)].count += 1
    }
}

// MARK: main loop

var ended = false
while !ended {
    autoreleasepool {
        // groups of `substeps` frames, each starting with a main sample
        var groups: [[CVPixelBuffer]] = []
        while groups.count < 4 && !ended {
            var group: [CVPixelBuffer] = []
            while group.count < substeps {
                guard let f = readFrame() else { ended = true; break }
                group.append(f)
            }
            if !group.isEmpty { groups.append(group) }
        }
        if groups.isEmpty { return }
        let main = groups.map { recognise($0[0]) }
        // frames between main sample k-1 and k, wanted if the text differs
        var todo: [(k: Int, j: Int, frame: CVPixelBuffer)] = []
        for k in 0..<groups.count {
            let before = k == 0 ? previous?.lines : main[k - 1]
            let between = k == 0 ? (previous?.tail ?? []) : Array(groups[k - 1].dropFirst())
            if let before = before, !sameText(before, main[k]) {
                for (j, f) in between.enumerated() { todo.append((k, j, f)) }
            }
        }
        let extra = todo.map { recognise($0.frame) }
        recognised += main.count + extra.count
        for k in 0..<groups.count {
            let index = frameIndex + k * substeps
            for (i, item) in todo.enumerated() where item.k == k { emitSample(index - substeps + 1 + item.j, extra[i]) }
            emitSample(index, main[k])
        }
        previous = (main[groups.count - 1], Array(groups[groups.count - 1].dropFirst()))
        frameIndex += (groups.count - 1) * substeps + groups[groups.count - 1].count
    }
}
ffmpeg.waitUntilExit()
errorsRead.wait()
if ffmpeg.terminationStatus != 0 {
    die(String(data: errorText, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "ffmpeg failed")
}
if frameIndex == 0 { die("ffmpeg produced no video frames") }

var footer: [String: Any] = ["done": true, "duration": r4(start + Double(frameIndex) / rate), "recognised": recognised]
// Language of the text that stays on screen; passing clutter is often misread as random languages.
let steady = seen.filter { $0.value.count >= 3 }
let centred = steady.filter { $0.value.centred }.keys.sorted().joined(separator: "\n")
let recognizer = NLLanguageRecognizer()
recognizer.processString(centred.count >= 20 ? centred : steady.keys.sorted().joined(separator: "\n"))
if let l = recognizer.dominantLanguage { footer["language"] = l.rawValue }
emit(footer)
