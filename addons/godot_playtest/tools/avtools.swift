// Built-in macOS fallback for Godot Playtest Studio when ffmpeg is unavailable.
//   swift avtools.swift frames <video> <seconds>=<out.jpg> [...]
//   swift avtools.swift testvideo <out.mov> <seconds>
//   swift avtools.swift length <video>
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

func frames(_ video: String, _ pairs: [String]) {
    let asset = AVURLAsset(url: URL(fileURLWithPath: video))
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    generator.maximumSize = CGSize(width: 960, height: 960)
    var wrote = 0
    for pair in pairs {
        let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2, let seconds = Double(parts[0]) else { fail("bad pair \(pair)") }
        do {
            let image = try generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil)
            let url = URL(fileURLWithPath: parts[1]) as CFURL
            guard let dest = CGImageDestinationCreateWithURL(url, UTType.jpeg.identifier as CFString, 1, nil) else { fail("can't write \(parts[1])") }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            if CGImageDestinationFinalize(dest) { wrote += 1 }
        } catch {
            FileHandle.standardError.write("frame at \(seconds) s: \(error.localizedDescription)\n".data(using: .utf8)!)
        }
    }
    print("frames \(wrote)/\(pairs.count)")
}

func testVideo(_ path: String, _ seconds: Int) {
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.removeItem(at: url)
    let width = 640, height = 360, fps = 30
    guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { fail("can't open \(path)") }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    for frame in 0..<(seconds * fps) {
        while !input.isReadyForMoreMediaData { usleep(1000) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
        guard let pixels = buffer else { fail("no pixel buffer") }
        CVPixelBufferLockBaseAddress(pixels, [])
        let second = frame / fps
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixels),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        let hue = CGFloat(second % 12) / 12.0
        context.setFillColor(CGColor(red: hue, green: 1 - hue, blue: 0.4, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: (frame % fps) * width / fps, y: 0, width: 16, height: height))
        for s in 0...second { context.fill(CGRect(x: 8 + (s % 60) * 10, y: 8, width: 8, height: 24)) }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    if writer.status != .completed { fail("writer: \(writer.error?.localizedDescription ?? "failed")") }
    print("testvideo \(path) \(seconds) s")
}

func length(_ video: String) {
    let asset = AVURLAsset(url: URL(fileURLWithPath: video))
    print(String(format: "%.3f", CMTimeGetSeconds(asset.duration)))
}

let args = CommandLine.arguments
guard args.count >= 3 else { fail("usage: avtools.swift frames|testvideo|length ...") }
switch args[1] {
case "frames": frames(args[2], Array(args.dropFirst(3)))
case "testvideo": testVideo(args[2], args.count > 3 ? Int(args[3]) ?? 60 : 60)
case "length": length(args[2])
default: fail("unknown command \(args[1])")
}
