import Foundation
import CoreGraphics

public enum PSDError: LocalizedError {
    case badImage
    public var errorDescription: String? { "The Photoshop file could not be written." }
}

/// Writes a layered Photoshop file: 8-bit RGB with transparency, one named pixel layer per
/// card element, plus the flattened card for apps that only read the preview.
/// Text layers are rasterised in this version.
public enum PSDExporter {
    public enum BlendMode: String, Sendable {
        case normal = "norm", multiply = "mul ", screen = "scrn"
    }

    public struct Layer {
        public let name: String
        public let image: CGImage
        public let blendMode: BlendMode
        public init(name: String, image: CGImage, blendMode: BlendMode = .normal) {
            self.blendMode = blendMode
            self.name = name
            self.image = image
        }
    }

    /// `layers` are ordered bottom to top. Every image must be the same size as `composite`.
    public static func data(composite: CGImage, layers: [Layer]) throws -> Data {
        guard let flat = RGBABitmap(composite) else { throw PSDError.badImage }
        let width = flat.width, height = flat.height

        var out = Writer()
        // File header
        out.ascii("8BPS")
        out.u16(1)
        out.zeros(6)
        out.u16(4)                       // channels: R, G, B + transparency
        out.u32(UInt32(height))
        out.u32(UInt32(width))
        out.u16(8)                       // bits per channel
        out.u16(3)                       // RGB
        out.u32(0)                       // colour mode data

        // Image resources: 144 dpi, so the 3200 x 1800 file reads as a 2x asset.
        var resources = Writer()
        resources.ascii("8BIM")
        resources.u16(1005)
        resources.u16(0)                 // empty name
        resources.u32(16)
        resources.u32(144 << 16); resources.u16(1); resources.u16(1)
        resources.u32(144 << 16); resources.u16(1); resources.u16(1)
        out.u32(UInt32(resources.data.count))
        out.append(resources.data)

        // Layer records and their pixel data
        var records = Writer()
        var pixels = Writer()
        var count = 0
        for layer in layers {
            guard let bitmap = RGBABitmap(layer.image), bitmap.width == width, bitmap.height == height,
                  let b = bitmap.opaqueBounds() else { continue }          // skip empty layers
            count += 1
            records.i32(Int32(b.y)); records.i32(Int32(b.x))
            records.i32(Int32(b.y + b.height)); records.i32(Int32(b.x + b.width))
            records.u16(4)
            var channelData: [Data] = []
            for (id, offset) in [(-1, 3), (0, 0), (1, 1), (2, 2)] {
                let packed = packChannel(bitmap, offset: offset, x: b.x, y: b.y, width: b.width, height: b.height)
                records.i16(Int16(id))
                records.u32(UInt32(packed.count))
                channelData.append(packed)
            }
            records.ascii("8BIM")
            records.ascii(layer.blendMode.rawValue)
            records.u8(255)              // opacity
            records.u8(0)                // clipping
            records.u8(0)                // flags: visible
            records.u8(0)

            var extra = Writer()
            extra.u32(0)                 // no layer mask
            extra.u32(0)                 // no blending ranges
            extra.pascal(layer.name, padTo: 4)
            // Unicode layer name
            let utf16 = Array(layer.name.utf16)
            var luni = Writer()
            luni.u32(UInt32(utf16.count))
            utf16.forEach { luni.u16($0) }
            if luni.data.count % 4 != 0 { luni.zeros(4 - luni.data.count % 4) }
            extra.ascii("8BIM"); extra.ascii("luni")
            extra.u32(UInt32(luni.data.count))
            extra.append(luni.data)

            records.u32(UInt32(extra.data.count))
            records.append(extra.data)
            channelData.forEach { pixels.append($0) }
        }

        var layerInfo = Writer()
        layerInfo.i16(Int16(-count))     // negative: the composite's first alpha channel is transparency
        layerInfo.append(records.data)
        layerInfo.append(pixels.data)
        if layerInfo.data.count % 2 != 0 { layerInfo.zeros(1) }

        var section = Writer()
        section.u32(UInt32(layerInfo.data.count))
        section.append(layerInfo.data)
        section.u32(0)                   // no global layer mask
        out.u32(UInt32(section.data.count))
        out.append(section.data)

        // Flattened image: all row lengths for every channel, then the packed rows.
        out.u16(1)                       // RLE
        var lengths = Writer()
        var rows = Writer()
        for offset in [0, 1, 2, 3] {
            packRows(flat, offset: offset, x: 0, y: 0, width: width, height: height, lengths: &lengths, rows: &rows)
        }
        out.append(lengths.data)
        out.append(rows.data)
        return out.data
    }

    // MARK: - Pixel packing

    private static func packChannel(_ bitmap: RGBABitmap, offset: Int, x: Int, y: Int, width: Int, height: Int) -> Data {
        var lengths = Writer(), rows = Writer()
        packRows(bitmap, offset: offset, x: x, y: y, width: width, height: height, lengths: &lengths, rows: &rows)
        var out = Writer()
        out.u16(1)                       // RLE
        out.append(lengths.data)
        out.append(rows.data)
        return out.data
    }

    private static func packRows(_ bitmap: RGBABitmap, offset: Int, x: Int, y: Int, width: Int, height: Int,
                                 lengths: inout Writer, rows: inout Writer) {
        var row = [UInt8](repeating: 0, count: width)
        var packed = [UInt8]()
        packed.reserveCapacity(width + width / 64 + 8)
        bitmap.pixels.withUnsafeBufferPointer { px in
            for r in 0..<height {
                var p = ((y + r) * bitmap.width + x) * 4 + offset
                for c in 0..<width { row[c] = px[p]; p += 4 }
                packed.removeAll(keepingCapacity: true)
                packBits(row, into: &packed)
                lengths.u16(UInt16(packed.count))
                rows.data.append(contentsOf: packed)
            }
        }
    }

    /// PackBits run-length encoding, as Photoshop expects for each scan line.
    static func packBits(_ src: [UInt8], into out: inout [UInt8]) {
        let n = src.count
        var i = 0
        while i < n {
            // Length of the run starting here
            var run = 1
            while i + run < n && run < 128 && src[i + run] == src[i] { run += 1 }
            if run >= 3 {
                out.append(UInt8(bitPattern: Int8(1 - run)))
                out.append(src[i])
                i += run
                continue
            }
            // Literal stretch, up to the next run of three or more
            let start = i
            var len = 0
            while i < n && len < 128 {
                if i + 2 < n && src[i] == src[i + 1] && src[i] == src[i + 2] { break }
                i += 1
                len += 1
            }
            out.append(UInt8(len - 1))
            out.append(contentsOf: src[start..<start + len])
        }
    }

    // MARK: - Big-endian writer

    struct Writer {
        var data = Data()
        mutating func u8(_ v: UInt8) { data.append(v) }
        mutating func u16(_ v: UInt16) { data.append(UInt8(v >> 8)); data.append(UInt8(v & 0xFF)) }
        mutating func i16(_ v: Int16) { u16(UInt16(bitPattern: v)) }
        mutating func u32(_ v: UInt32) { u16(UInt16(v >> 16)); u16(UInt16(v & 0xFFFF)) }
        mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
        mutating func zeros(_ n: Int) { data.append(contentsOf: [UInt8](repeating: 0, count: n)) }
        mutating func ascii(_ s: String) { data.append(contentsOf: Array(s.utf8)) }
        mutating func append(_ d: Data) { data.append(d) }
        /// Length-prefixed MacRoman-style name, padded so the whole thing is a multiple of `padTo`.
        mutating func pascal(_ s: String, padTo: Int) {
            let bytes = Array(s.unicodeScalars.map { $0.isASCII ? UInt8($0.value) : UInt8(ascii: "?") }.prefix(255))
            u8(UInt8(bytes.count))
            data.append(contentsOf: bytes)
            let total = 1 + bytes.count
            if total % padTo != 0 { zeros(padTo - total % padTo) }
        }
    }
}
