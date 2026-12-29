import Foundation
import Compression

/// Minimal ZIP reader/writer (store + deflate) built on Apple's Compression framework.
enum Zip {
    struct Entry { var path: String; var data: Data }

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ d: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        d.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            for b in p { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFFFFFF
    }

    static func deflate(_ d: Data) -> Data? {
        if d.isEmpty { return nil }
        let cap = d.count + 1024
        var out = Data(count: cap)
        let n = out.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) -> Int in
            d.withUnsafeBytes { (i: UnsafeRawBufferPointer) -> Int in
                compression_encode_buffer(o.bindMemory(to: UInt8.self).baseAddress!, cap,
                                          i.bindMemory(to: UInt8.self).baseAddress!, d.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 && n < d.count else { return nil }
        return out.prefix(n)
    }

    static func inflate(_ d: Data, size: Int) -> Data? {
        if size == 0 { return Data() }
        var out = Data(count: size)
        let n = out.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) -> Int in
            d.withUnsafeBytes { (i: UnsafeRawBufferPointer) -> Int in
                compression_decode_buffer(o.bindMemory(to: UInt8.self).baseAddress!, size,
                                          i.bindMemory(to: UInt8.self).baseAddress!, d.count, nil, COMPRESSION_ZLIB)
            }
        }
        return n == size ? out : nil
    }

    private static func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    private static func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)] }

    static func create(_ entries: [Entry]) -> Data {
        var out = Data()
        var central = Data()
        for e in entries {
            let name = Data(e.path.utf8)
            let crc = crc32(e.data)
            let comp = deflate(e.data)
            let method = comp == nil ? 0 : 8
            let body = comp ?? e.data
            let offset = UInt32(out.count)
            var local: [UInt8] = le32(0x04034b50) + le16(20) + le16(0x0800) + le16(method) + le16(0) + le16(0x21)
            local += le32(crc) + le32(UInt32(body.count)) + le32(UInt32(e.data.count)) + le16(name.count) + le16(0)
            out.append(contentsOf: local); out.append(name); out.append(body)
            var cd: [UInt8] = le32(0x02014b50) + le16(20) + le16(20) + le16(0x0800) + le16(method) + le16(0) + le16(0x21)
            cd += le32(crc) + le32(UInt32(body.count)) + le32(UInt32(e.data.count)) + le16(name.count) + le16(0) + le16(0)
            cd += le16(0) + le16(0) + le32(0) + le32(offset)
            central.append(contentsOf: cd); central.append(name)
        }
        let cdOffset = UInt32(out.count)
        out.append(central)
        var end: [UInt8] = le32(0x06054b50) + le16(0) + le16(0) + le16(entries.count) + le16(entries.count)
        end += le32(UInt32(central.count)) + le32(cdOffset) + le16(0)
        out.append(contentsOf: end)
        return out
    }

    static func read(_ data: Data) -> [Entry]? {
        let b = [UInt8](data)
        func u16(_ o: Int) -> Int { o + 1 < b.count ? Int(b[o]) | Int(b[o + 1]) << 8 : 0 }
        func u32(_ o: Int) -> Int { o + 3 < b.count ? Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24 : 0 }
        guard b.count >= 22 else { return nil }
        var eocd = -1
        var i = b.count - 22
        let lowest = max(0, b.count - 22 - 65535)
        while i >= lowest {
            if b[i] == 0x50 && b[i + 1] == 0x4b && b[i + 2] == 0x05 && b[i + 3] == 0x06 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { return nil }
        let count = u16(eocd + 10)
        var p = u32(eocd + 16)
        var out: [Entry] = []
        for _ in 0..<count {
            guard u32(p) == 0x02014b50 else { break }
            let method = u16(p + 10)
            let csize = u32(p + 20), usize = u32(p + 24)
            let nlen = u16(p + 28), elen = u16(p + 30), clen = u16(p + 32)
            let loff = u32(p + 42)
            let name = String(decoding: b[(p + 46)..<min(b.count, p + 46 + nlen)], as: UTF8.self)
            p += 46 + nlen + elen + clen
            guard u32(loff) == 0x04034b50 else { continue }
            let start = loff + 30 + u16(loff + 26) + u16(loff + 28)
            guard start + csize <= b.count else { continue }
            if name.hasSuffix("/") { continue }
            let raw = data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + csize))
            if method == 0 { out.append(Entry(path: name, data: raw)) }
            else if method == 8, let d = inflate(raw, size: usize) { out.append(Entry(path: name, data: d)) }
        }
        return out
    }
}
