import Foundation

/// Conversion of Apple-optimized PNG files (CgBI) back to standard PNG.
///
/// Xcode converts PNGs inside an app bundle into a proprietary variant:
/// a `CgBI` chunk is added, the IDAT holds a raw DEFLATE stream (no zlib
/// header), and pixels are stored premultiplied in BGRA order. Browsers
/// cannot display those files, so icons extracted from an IPA are converted
/// back (docs/design/api/api.md). Non-CgBI data is returned unchanged;
/// formats outside the supported set return nil.
enum PNGConverter {
    private struct Chunk {
        let type: String
        let data: Data
    }

    static func convertCgBIToStandard(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard bytes.count > 8, Array(bytes[0..<8]) == signature else { return nil }

        var chunks: [Chunk] = []
        var offset = 8
        var hasCgBI = false
        while offset + 12 <= bytes.count {
            let length = Int(be32(bytes, offset))
            guard offset + 12 + length <= bytes.count else { return nil }
            let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            let chunkData = Data(bytes[(offset + 8)..<(offset + 8 + length)])
            chunks.append(Chunk(type: type, data: chunkData))
            if type == "CgBI" { hasCgBI = true }
            offset += 12 + length
            if type == "IEND" { break }
        }
        guard hasCgBI else { return data }
        guard let ihdr = chunks.first(where: { $0.type == "IHDR" }), ihdr.data.count == 13 else { return nil }

        let ihdrBytes = [UInt8](ihdr.data)
        let width = Int(be32(ihdrBytes, 0))
        let height = Int(be32(ihdrBytes, 4))
        let bitDepth = Int(ihdrBytes[8])
        let colorType = Int(ihdrBytes[9])
        let interlace = Int(ihdrBytes[12])
        // Dimensions are capped before any multiplication: width/height
        // come straight from the file, and width * bytesPerPixel * height
        // on unchecked values can overflow and trap. 4096 per side is far
        // beyond any app icon (the largest are a few hundred pixels).
        guard bitDepth == 8, interlace == 0,
              width > 0, height > 0, width <= 4096, height <= 4096
        else { return nil }
        let bytesPerPixel: Int
        switch colorType {
        case 6: bytesPerPixel = 4 // RGBA
        case 2: bytesPerPixel = 3 // RGB
        default: return nil
        }

        var idat = Data()
        for chunk in chunks where chunk.type == "IDAT" {
            idat.append(chunk.data)
        }
        guard !idat.isEmpty else { return nil }
        let rowBytes = width * bytesPerPixel
        let expectedSize = height * (rowBytes + 1)
        guard let inflated = try? Inflate.inflate(idat, maxOutput: expectedSize),
              inflated.count == expectedSize
        else { return nil }

        guard let unfiltered = unfilter([UInt8](inflated), width: width, height: height, bytesPerPixel: bytesPerPixel) else {
            return nil
        }

        // BGRA premultiplied -> RGBA straight alpha.
        var converted = [UInt8](repeating: 0, count: height * rowBytes)
        for row in 0..<height {
            for x in 0..<width {
                let p = (row * width + x) * bytesPerPixel
                let b = unfiltered[p]
                let g = unfiltered[p + 1]
                let r = unfiltered[p + 2]
                if bytesPerPixel == 4 {
                    let a = unfiltered[p + 3]
                    converted[p] = unpremultiply(r, alpha: a)
                    converted[p + 1] = unpremultiply(g, alpha: a)
                    converted[p + 2] = unpremultiply(b, alpha: a)
                    converted[p + 3] = a
                } else {
                    converted[p] = r
                    converted[p + 1] = g
                    converted[p + 2] = b
                }
            }
        }

        // Re-encode with filter 0 on every row.
        var raw = Data()
        raw.reserveCapacity(expectedSize)
        for row in 0..<height {
            raw.append(0)
            raw.append(contentsOf: converted[(row * rowBytes)..<((row + 1) * rowBytes)])
        }
        let newIDAT = ZlibStoredEncoder.encode(raw)

        var out = Data()
        out.append(contentsOf: signature)
        var wroteIDAT = false
        for chunk in chunks {
            if chunk.type == "CgBI" { continue }
            if chunk.type == "IDAT" {
                if !wroteIDAT {
                    appendChunk(&out, type: "IDAT", data: newIDAT)
                    wroteIDAT = true
                }
                continue
            }
            appendChunk(&out, type: chunk.type, data: chunk.data)
        }
        return out
    }

    // MARK: - Helpers

    private static func unpremultiply(_ value: UInt8, alpha: UInt8) -> UInt8 {
        if alpha == 0 { return 0 }
        if alpha == 255 { return value }
        let result = (Int(value) * 255 + Int(alpha) / 2) / Int(alpha)
        return UInt8(min(255, result))
    }

    /// Reverses PNG scanline filtering (filter types 0-4).
    private static func unfilter(_ data: [UInt8], width: Int, height: Int, bytesPerPixel: Int) -> [UInt8]? {
        let rowBytes = width * bytesPerPixel
        var out = [UInt8](repeating: 0, count: height * rowBytes)
        var sourceRow = 0
        for row in 0..<height {
            let filter = data[sourceRow]
            sourceRow += 1
            let rowStart = row * rowBytes
            let prevStart = rowStart - rowBytes
            for i in 0..<rowBytes {
                let raw = Int(data[sourceRow + i])
                let left = i >= bytesPerPixel ? Int(out[rowStart + i - bytesPerPixel]) : 0
                let up = row > 0 ? Int(out[prevStart + i]) : 0
                let upLeft = row > 0 && i >= bytesPerPixel ? Int(out[prevStart + i - bytesPerPixel]) : 0
                let value: Int
                switch filter {
                case 0: value = raw
                case 1: value = raw + left
                case 2: value = raw + up
                case 3: value = raw + (left + up) / 2
                case 4: value = raw + paeth(left: left, up: up, upLeft: upLeft)
                default: return nil
                }
                out[rowStart + i] = UInt8(value & 0xFF)
            }
            sourceRow += rowBytes
        }
        return out
    }

    private static func paeth(left: Int, up: Int, upLeft: Int) -> Int {
        let p = left + up - upLeft
        let pa = abs(p - left)
        let pb = abs(p - up)
        let pc = abs(p - upLeft)
        if pa <= pb, pa <= pc { return left }
        if pb <= pc { return up }
        return upLeft
    }

    private static func appendChunk(_ out: inout Data, type: String, data: Data) {
        var length = UInt32(data.count).bigEndian
        out.append(Data(bytes: &length, count: 4))
        let typeBytes = [UInt8](type.utf8)
        out.append(contentsOf: typeBytes)
        out.append(data)
        var crcInput = Data(typeBytes)
        crcInput.append(data)
        var crc = CRC32.compute(crcInput).bigEndian
        out.append(Data(bytes: &crc, count: 4))
    }

    private static func be32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }
}
