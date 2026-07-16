import Foundation
import Compression

// Minimal zip reader/writer, ported from index.html: central directory walk,
// stored + deflate entries, zip64-aware. want(name) lets callers skip media
// blobs without inflating them. The writer emits store-only entries for the
// Obsidian vault export.

public struct ZipEntry {
    public let name: String
    public let data: Data
}

public enum ZipError: Error {
    case notAZip
    case inflateFailed(String)
}

@inline(__always) private func u16(_ b: Data, _ o: Int) -> Int {
    Int(b[b.startIndex + o]) | Int(b[b.startIndex + o + 1]) << 8
}
@inline(__always) private func u32(_ b: Data, _ o: Int) -> UInt32 {
    UInt32(b[b.startIndex + o])
        | UInt32(b[b.startIndex + o + 1]) << 8
        | UInt32(b[b.startIndex + o + 2]) << 16
        | UInt32(b[b.startIndex + o + 3]) << 24
}
@inline(__always) private func u64(_ b: Data, _ o: Int) -> Int {
    Int(u32(b, o)) + Int(u32(b, o + 4)) * 4_294_967_296
}

func inflateRaw(_ input: Data, expectedSize: Int) throws -> Data {
    if input.isEmpty { return Data() }
    let dstCapacity = max(expectedSize, 64)
    var output = Data(count: dstCapacity)
    let written = output.withUnsafeMutableBytes { dst -> Int in
        input.withUnsafeBytes { src -> Int in
            compression_decode_buffer(
                dst.bindMemory(to: UInt8.self).baseAddress!, dstCapacity,
                src.bindMemory(to: UInt8.self).baseAddress!, input.count,
                nil, COMPRESSION_ZLIB)
        }
    }
    guard written > 0 else { throw ZipError.inflateFailed("decode_buffer returned \(written)") }
    output.removeSubrange(written..<output.count)
    return output
}

public func unzip(_ buf: Data, want: ((String) -> Bool)? = nil) throws -> [ZipEntry] {
    try unzipWalk(buf, want: want, progress: nil)
}

/// Read an archive without materializing it: the file is memory-mapped, the
/// central directory is walked from the end, and only entries `want` accepts
/// are ever touched — a 382 MB ChatGPT export with ~10 MB of wanted JSON
/// costs ~10 MB, not 382 (measured: 432 MB peak footprint fully-loaded vs
/// 29 MB mapped). `progress` fires with each wanted entry's name before it
/// inflates, so large imports can show what they're doing.
public func unzip(url: URL, want: ((String) -> Bool)? = nil,
                  progress: ((String) -> Void)? = nil) throws -> [ZipEntry] {
    let data = try Data(contentsOf: url, options: [.mappedIfSafe])
    return try unzipWalk(data, want: want, progress: progress)
}

private func unzipWalk(_ buf: Data, want: ((String) -> Bool)?,
                       progress: ((String) -> Void)?) throws -> [ZipEntry] {
    let b = buf
    let len = b.count
    var eocd = -1
    if len >= 22 {
        var i = len - 22
        let lo = max(0, len - 22 - 65536)
        while i >= lo {
            if u32(b, i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
    }
    guard eocd >= 0 else { throw ZipError.notAZip }
    var count = u16(b, eocd + 10)
    var cdOff = Int(u32(b, eocd + 16))
    if count == 0xffff || cdOff == 0xffffffff {          // zip64
        var i = eocd - 20
        let lo = max(0, eocd - 20 - 1024)
        while i >= lo {
            if u32(b, i) == 0x07064b50 {
                let z = u64(b, i + 8)
                if z + 56 <= len, u32(b, z) == 0x06064b50 {
                    count = u64(b, z + 32)
                    cdOff = u64(b, z + 48)
                }
                break
            }
            i -= 1
        }
    }
    var out: [ZipEntry] = []
    var p = cdOff
    var n = 0
    while n < count && p + 46 <= len {
        if u32(b, p) != 0x02014b50 { break }
        let method = u16(b, p + 10)
        let nameLen = u16(b, p + 28), extraLen = u16(b, p + 30), cmtLen = u16(b, p + 32)
        var csize = Int(u32(b, p + 20)), usize = Int(u32(b, p + 24)), lho = Int(u32(b, p + 42))
        let nameData = b.subdata(in: (b.startIndex + p + 46)..<(b.startIndex + p + 46 + nameLen))
        let name = String(decoding: nameData, as: UTF8.self)
        // zip64 extra field
        if csize == 0xffffffff || usize == 0xffffffff || lho == 0xffffffff {
            var e = p + 46 + nameLen
            let eEnd = e + extraLen
            while e + 4 <= eEnd {
                let id = u16(b, e), sz = u16(b, e + 2)
                var f = e + 4
                if id == 1 {
                    if usize == 0xffffffff { usize = u64(b, f); f += 8 }
                    if csize == 0xffffffff { csize = u64(b, f); f += 8 }
                    if lho == 0xffffffff { lho = u64(b, f); f += 8 }
                }
                e += 4 + sz
            }
        }
        p += 46 + nameLen + extraLen + cmtLen
        n += 1
        if name.hasSuffix("/") || usize == 0 { continue }
        if let want, !want(name) { continue }
        progress?(name)
        guard lho + 30 <= len, u32(b, lho) == 0x04034b50 else { continue }
        let dataOff = lho + 30 + u16(b, lho + 26) + u16(b, lho + 28)
        guard dataOff + csize <= len else { continue }
        let raw = b.subdata(in: (b.startIndex + dataOff)..<(b.startIndex + dataOff + csize))
        let data: Data
        if method == 0 { data = raw }
        else if method == 8 { data = try inflateRaw(raw, expectedSize: usize) }
        else { continue }
        out.append(ZipEntry(name: name, data: data))
    }
    return out
}

// MARK: - store-only writer (Obsidian vault export)

let crcTable: [UInt32] = {
    (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }
}()

public func crc32(_ data: Data) -> UInt32 {
    var c: UInt32 = 0xffffffff
    for byte in data {
        c = crcTable[Int((c ^ UInt32(byte)) & 0xff)] ^ (c >> 8)
    }
    return c ^ 0xffffffff
}

public struct ZipFileSpec {
    public let name: String
    public let text: String
    public init(name: String, text: String) {
        self.name = name
        self.text = text
    }
}

public func zipStore(_ files: [ZipFileSpec]) -> Data {
    var parts = Data()
    var central = Data()
    var off = 0
    func put32(_ d: inout Data, _ v: UInt32) {
        d.append(contentsOf: [UInt8(v & 255), UInt8((v >> 8) & 255), UInt8((v >> 16) & 255), UInt8((v >> 24) & 255)])
    }
    func put16(_ d: inout Data, _ v: Int) {
        d.append(contentsOf: [UInt8(v & 255), UInt8((v >> 8) & 255)])
    }
    for f in files {
        let nm = Data(f.name.utf8)
        let data = Data(f.text.utf8)
        let crc = crc32(data)
        var h = Data()
        put32(&h, 0x04034b50); put16(&h, 20); put16(&h, 0x0800); put16(&h, 0); put16(&h, 0); put16(&h, 0)
        put32(&h, crc); put32(&h, UInt32(data.count)); put32(&h, UInt32(data.count)); put16(&h, nm.count); put16(&h, 0)
        parts.append(h); parts.append(nm); parts.append(data)
        var c = Data()
        put32(&c, 0x02014b50); put16(&c, 20); put16(&c, 20); put16(&c, 0x0800); put16(&c, 0); put16(&c, 0); put16(&c, 0)
        put32(&c, crc); put32(&c, UInt32(data.count)); put32(&c, UInt32(data.count)); put16(&c, nm.count)
        put16(&c, 0); put16(&c, 0); put16(&c, 0); put16(&c, 0); put32(&c, 0); put32(&c, UInt32(off))
        central.append(c); central.append(nm)
        off += 30 + nm.count + data.count
    }
    var e = Data()
    put32(&e, 0x06054b50); put16(&e, 0); put16(&e, 0); put16(&e, files.count); put16(&e, files.count)
    put32(&e, UInt32(central.count)); put32(&e, UInt32(off)); put16(&e, 0)
    var out = parts
    out.append(central)
    out.append(e)
    return out
}
