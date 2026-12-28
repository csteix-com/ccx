import Compression
import CoreGraphics
import Foundation

/// Resolution-normalized sRGB visual fingerprint used to identify matching images across
/// capture history, clipboard round-trips, and active floating pins.
public struct ImageFingerprint: Equatable, Codable, Sendable {
    private static let sampleSide = 48
    private static let sampleByteCount = sampleSide * sampleSide * 4
    private static let channelTolerance = 2
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    public let pixelWidth: Int
    public let pixelHeight: Int
    private let rgbaSamples: [UInt8]

    private enum CodingKeys: String, CodingKey {
        case pixelWidth
        case pixelHeight
        case rgbaSamples
        case compressedRGBA
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let width = try container.decode(Int.self, forKey: .pixelWidth)
        let height = try container.decode(Int.self, forKey: .pixelHeight)
        guard width > 0, height > 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .pixelWidth,
                in: container,
                debugDescription: "Invalid ImageFingerprint dimensions."
            )
        }
        if container.contains(.compressedRGBA) {
            let compressed = try container.decode(Data.self, forKey: .compressedRGBA)
            guard compressed.count > 0, compressed.count < Self.sampleByteCount else {
                throw DecodingError.dataCorruptedError(
                    forKey: .compressedRGBA,
                    in: container,
                    debugDescription: "Invalid ImageFingerprint compressed sample payload size."
                )
            }
            var decodedBuffer = [UInt8](repeating: 0, count: Self.sampleByteCount + 1)
            let decodedSize = decodedBuffer.withUnsafeMutableBufferPointer { dst -> Int in
                guard let dstBase = dst.baseAddress else { return 0 }
                return compressed.withUnsafeBytes { srcRaw -> Int in
                    guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dstBase, dst.count,
                        srcBase, srcRaw.count,
                        nil,
                        COMPRESSION_LZFSE
                    )
                }
            }
            guard decodedSize == Self.sampleByteCount else {
                throw DecodingError.dataCorruptedError(
                    forKey: .compressedRGBA,
                    in: container,
                    debugDescription: "Invalid ImageFingerprint decompressed sample payload."
                )
            }
            self.pixelWidth = width
            self.pixelHeight = height
            self.rgbaSamples = Array(decodedBuffer.prefix(Self.sampleByteCount))
            return
        }
        let encodedSamples = try container.decode(Data.self, forKey: .rgbaSamples)
        guard encodedSamples.count == Self.sampleByteCount else {
            throw DecodingError.dataCorruptedError(
                forKey: .rgbaSamples,
                in: container,
                debugDescription: "Invalid ImageFingerprint sample payload."
            )
        }
        self.pixelWidth = width
        self.pixelHeight = height
        self.rgbaSamples = [UInt8](encodedSamples)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pixelWidth, forKey: .pixelWidth)
        try container.encode(pixelHeight, forKey: .pixelHeight)
        if rgbaSamples.count == Self.sampleByteCount {
            var compressedBuffer = [UInt8](repeating: 0, count: Self.sampleByteCount)
            let compressedSize = compressedBuffer.withUnsafeMutableBufferPointer { dst -> Int in
                guard let dstBase = dst.baseAddress else { return 0 }
                return rgbaSamples.withUnsafeBufferPointer { src -> Int in
                    guard let srcBase = src.baseAddress else { return 0 }
                    return compression_encode_buffer(
                        dstBase, dst.count,
                        srcBase, src.count,
                        nil,
                        COMPRESSION_LZFSE
                    )
                }
            }
            if compressedSize > 0 && compressedSize < Self.sampleByteCount {
                try container.encode(Data(compressedBuffer.prefix(compressedSize)), forKey: .compressedRGBA)
                return
            }
        }
        try container.encode(Data(rgbaSamples), forKey: .rgbaSamples)
    }

    public init(image: CGImage) {
        self.pixelWidth = image.width
        self.pixelHeight = image.height
        self.rgbaSamples = Self.computeSamples(from: image)
    }

    /// Returns `true` when both images have identical pixel dimensions and every normalized
    /// sRGB channel sample matches within `<= 2` levels (absorbing PNG/colorspace rounding).
    public func matches(_ other: ImageFingerprint) -> Bool {
        guard pixelWidth == other.pixelWidth,
              pixelHeight == other.pixelHeight,
              !rgbaSamples.isEmpty,
              rgbaSamples.count == other.rgbaSamples.count
        else { return false }

        for idx in 0..<rgbaSamples.count {
            if abs(Int(rgbaSamples[idx]) - Int(other.rgbaSamples[idx])) > Self.channelTolerance {
                return false
            }
        }
        return true
    }

    private static func computeSamples(from image: CGImage) -> [UInt8] {
        guard image.width > 0, image.height > 0, let colorSpace = sRGBColorSpace else { return [] }
        let side = sampleSide
        let bytesPerRow = side * 4
        var buffer = [UInt8](repeating: 0, count: side * bytesPerRow)
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn = buffer.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: side,
                      height: side,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  )
            else { return false }
            context.interpolationQuality = .medium
            context.clear(CGRect(x: 0, y: 0, width: side, height: side))
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? buffer : []
    }
}

/// Content identity used to prevent duplicate on-screen pins for the same image, text, or color.
public enum PinContentIdentity: Equatable, Sendable {
    case image(ImageFingerprint, historyEntryID: UUID? = nil)
    case text(String)
    case color(CCXColorSample)

    public func matches(_ other: PinContentIdentity) -> Bool {
        switch (self, other) {
        case let (.image(lhsFP, lhsID), .image(rhsFP, rhsID)):
            if let lhsID, let rhsID, lhsID == rhsID {
                return true
            }
            return lhsFP.matches(rhsFP)
        case let (.text(lhs), .text(rhs)):
            return lhs == rhs
        case let (.color(lhs), .color(rhs)):
            return lhs == rhs
        default:
            return false
        }
    }
}
