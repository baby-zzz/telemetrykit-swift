import Compression
import Foundation

/// RFC 1952 gzip compression and decompression using Apple's `Compression` framework (zero third-party dependencies).
public enum ReplayGzip {
    public enum Error: Swift.Error, Equatable, Sendable {
        case compressionFailed
        case invalidHeader
        case decompressionFailed
        case checksumMismatch
        case sizeMismatch
    }

    private static let header = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff])
    private static let chunkSize = 16 * 1024

    private static let crcTable: [UInt32] = (0..<256).map { entry in
        var crc = UInt32(entry)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1
        }
        return crc
    }

    /// Standard IEEE 802.3 CRC-32 used in RFC 1952 trailers.
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8)
        }
        return crc ^ 0xffff_ffff
    }

    /// Compresses `data` into a standard RFC 1952 gzip stream (`0x1f 0x8b ...` + CRC32 + ISIZE trailer).
    public static func compress(_ data: Data) throws -> Data {
        var out = header
        if data.isEmpty {
            // Empty final DEFLATE block (BFINAL=1, BTYPE=01, EOB=0000000)
            out.append(contentsOf: [0x03, 0x00])
        } else {
            out.append(try process(data, operation: COMPRESSION_STREAM_ENCODE))
        }
        appendLittleEndian(crc32(data), to: &out)
        appendLittleEndian(UInt32(truncatingIfNeeded: data.count), to: &out)
        return out
    }

    /// Decompresses an RFC 1952 gzip stream and verifies its CRC32 and ISIZE trailer.
    public static func decompress(_ data: Data) throws -> Data {
        let bytes = data.startIndex == 0 ? data : Data(data)
        guard bytes.count >= 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 0x08 else {
            throw Error.invalidHeader
        }
        let flags = bytes[3]
        var offset = 10
        if (flags & 0x04) != 0 {
            guard offset + 2 <= bytes.count - 8 else { throw Error.invalidHeader }
            let extraLen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + extraLen
        }
        if (flags & 0x08) != 0 { offset = try skipZeroTerminated(in: bytes, from: offset) }
        if (flags & 0x10) != 0 { offset = try skipZeroTerminated(in: bytes, from: offset) }
        if (flags & 0x02) != 0 { offset += 2 }
        guard offset <= bytes.count - 8 else { throw Error.invalidHeader }

        let deflateData = Data(bytes[offset..<(bytes.count - 8)])
        let inflated = try process(deflateData, operation: COMPRESSION_STREAM_DECODE)
        let trailerOffset = bytes.count - 8
        let expectedCRC = readLittleEndianUInt32(from: bytes, at: trailerOffset)
        let expectedSize = readLittleEndianUInt32(from: bytes, at: trailerOffset + 4)
        guard crc32(inflated) == expectedCRC else { throw Error.checksumMismatch }
        guard UInt32(truncatingIfNeeded: inflated.count) == expectedSize else { throw Error.sizeMismatch }
        return inflated
    }

    private static func skipZeroTerminated(in data: Data, from start: Int) throws -> Int {
        var index = start
        while index < data.count - 8 {
            if data[index] == 0 { return index + 1 }
            index += 1
        }
        throw Error.invalidHeader
    }

    private static func process(_ input: Data, operation: compression_stream_operation) throws -> Data {
        var dummy: UInt8 = 0
        return try withUnsafeMutablePointer(to: &dummy) { dummyPtr in
            var stream = compression_stream(dst_ptr: dummyPtr, dst_size: 0, src_ptr: dummyPtr, src_size: 0, state: nil)
            guard compression_stream_init(&stream, operation, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw operation == COMPRESSION_STREAM_ENCODE ? Error.compressionFailed : Error.decompressionFailed
            }
            defer { compression_stream_destroy(&stream) }
            var output = Data()
            var scratch = [UInt8](repeating: 0, count: chunkSize)
            try input.withUnsafeBytes { rawSrc in
                let srcPtr = rawSrc.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummyPtr)
                stream.src_ptr = srcPtr
                stream.src_size = input.count
                let flags = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                while true {
                    let status: compression_status = try scratch.withUnsafeMutableBufferPointer { dstBuf in
                        guard let dstBase = dstBuf.baseAddress else {
                            throw operation == COMPRESSION_STREAM_ENCODE ? Error.compressionFailed : Error.decompressionFailed
                        }
                        stream.dst_ptr = dstBase
                        stream.dst_size = chunkSize
                        return compression_stream_process(&stream, flags)
                    }
                    let written = chunkSize - stream.dst_size
                    if written > 0 { output.append(contentsOf: scratch.prefix(written)) }
                    if status == COMPRESSION_STATUS_END { break }
                    if status == COMPRESSION_STATUS_ERROR {
                        throw operation == COMPRESSION_STREAM_ENCODE ? Error.compressionFailed : Error.decompressionFailed
                    }
                }
            }
            return output
        }
    }

    private static func appendLittleEndian(_ value: UInt32, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func readLittleEndianUInt32(from data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex.advanced(by: offset)
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }
}
