import Foundation

struct BilibiliDanmakuSource: Equatable {
    let cid: Int64
    let referer: String
    let duration: Double
}

struct DanmakuComment {
    enum Mode: Int {
        case scroll = 1, bottom = 4, top = 5, reverse = 6

        var moves: Bool { self == .scroll || self == .reverse }
    }

    let time: Double
    let mode: Mode
    let fontSize: Int
    let color: UInt32
    let text: String
}

enum BilibiliDanmaku {
    static let segmentDuration: Double = 360

    // DmSegMobileReply.elems is field 1. Only the ordinary display fields of
    // DanmakuElem are needed. Unknown protobuf fields can be skipped.
    static func decode(_ data: Data) throws -> [DanmakuComment] {
        guard data.count <= 4 * 1024 * 1024 else { throw InvalidSegment() }
        var entries: [DanmakuComment] = []
        var reader = Reader(bytes: Array(data))
        while !reader.isEmpty && entries.count < 6_000 {
            let tag = try reader.varint()
            if tag == 10 {
                let range = try reader.block()
                var fields = Reader(bytes: reader.bytes, offset: range.lowerBound, end: range.upperBound)
                if let entry = try fields.comment() { entries.append(entry) }
            } else {
                try reader.skip(tag)
            }
        }
        return entries.sorted { $0.time < $1.time }
    }

    private struct InvalidSegment: Error {}

    private struct Reader {
        let bytes: [UInt8]
        private(set) var offset: Int
        let end: Int
        var isEmpty: Bool { offset == end }

        init(bytes: [UInt8], offset: Int = 0, end: Int? = nil) {
            self.bytes = bytes
            self.offset = offset
            self.end = end ?? bytes.count
        }

        mutating func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, to: 64, by: 7) {
                guard offset < end else { throw InvalidSegment() }
                let byte = bytes[offset]
                offset += 1
                guard shift < 63 || byte <= 1 else { throw InvalidSegment() }
                value |= UInt64(byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
            }
            throw InvalidSegment()
        }

        private mutating func take(_ length: UInt64) throws -> Range<Int> {
            guard length <= UInt64(end - offset) else { throw InvalidSegment() }
            let start = offset
            offset += Int(length)
            return start..<offset
        }

        mutating func block() throws -> Range<Int> {
            let length = try varint()
            return try take(length)
        }

        mutating func skip(_ tag: UInt64) throws {
            guard tag >> 3 != 0 else { throw InvalidSegment() }
            switch tag & 7 {
            case 0: _ = try varint()
            case 1: _ = try take(8)
            case 2: _ = try block()
            case 5: _ = try take(4)
            default: throw InvalidSegment()
            }
        }

        mutating func comment() throws -> DanmakuComment? {
            var progress: UInt64 = 0
            var mode: UInt64 = 0
            var size: UInt64 = 25
            var color: UInt64 = 0
            var text = ""
            while !isEmpty {
                let tag = try varint()
                switch tag {
                case 16: progress = try varint()
                case 24: mode = try varint()
                case 32: size = try varint()
                case 40: color = try varint()
                case 58:
                    let range = try block()
                    if range.count <= 2_048 {
                        text = String(decoding: bytes[range], as: UTF8.self)
                    }
                default: try skip(tag)
                }
            }

            // Bilibili modes 2 and 3 are legacy right-to-left comments.
            let displayMode = mode == 2 || mode == 3 ? .scroll : Int(exactly: mode).flatMap(DanmakuComment.Mode.init(rawValue:))
            let singleLine = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard let displayMode, !singleLine.isEmpty else { return nil }
            return DanmakuComment(time: Double(progress) / 1_000, mode: displayMode,
                                  fontSize: Int(min(size, 64)), color: UInt32(color & 0xff_ffff),
                                  text: String(singleLine.prefix(180)))
        }
    }
}
