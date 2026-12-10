import Foundation

/// Interns byte strings without allocating on a hit. Index 0 is always "".
final class ByteInterner {
    private var buckets: [UInt64: [Int32]] = [:]
    private var bytes: [[UInt8]] = []
    private(set) var strings: [String] = []
    /// Strings added since the last `takeNew()`.
    private var pendingFrom = 0

    init() { _ = intern(UnsafePointer(bitPattern: 1)!, 0) }

    @inline(__always)
    func intern(_ p: UnsafePointer<UInt8>, _ n: Int) -> Int32 {
        var h: UInt64 = 0xcbf29ce484222325
        for i in 0..<n { h = (h ^ UInt64(p[i])) &* 0x100000001b3 }
        if let candidates = buckets[h] {
            for idx in candidates {
                let stored = bytes[Int(idx)]
                if stored.count == n, stored.withUnsafeBufferPointer({ memcmp($0.baseAddress!, p, n) == 0 || n == 0 }) {
                    return idx
                }
            }
        }
        let idx = Int32(bytes.count)
        let copy = Array(UnsafeBufferPointer(start: p, count: n))
        bytes.append(copy)
        strings.append(String(decoding: copy, as: UTF8.self))
        buckets[h, default: []].append(idx)
        return idx
    }

    func intern(_ s: String) -> Int32 {
        var s = s
        return s.withUTF8 { buf in
            buf.baseAddress.map { intern($0, buf.count) } ?? 0
        }
    }

    func takeNew() -> [String] {
        defer { pendingFrom = strings.count }
        return Array(strings[pendingFrom...])
    }
}

/// Turns libxml2 events from export.xml into records and element trees, in batches.
///
/// Records are kept lean for speed. Workouts, correlations and activity summaries are rare, so
/// they are kept whole as trees and the writer picks out what it needs.
final class HealthXMLReader: SAXHandler {
    private static let nRecord = XMLName.make("Record")
    private static let nMetadataEntry = XMLName.make("MetadataEntry")
    private static let nHRVList = XMLName.make("HeartRateVariabilityMetadataList")
    private static let nBeat = XMLName.make("InstantaneousBeatsPerMinute")
    private static let nHealthData = XMLName.make("HealthData")
    private static let nType = XMLName.make("type")
    private static let nSourceName = XMLName.make("sourceName")
    private static let nSourceVersion = XMLName.make("sourceVersion")
    private static let nDevice = XMLName.make("device")
    private static let nUnit = XMLName.make("unit")
    private static let nCreationDate = XMLName.make("creationDate")
    private static let nStartDate = XMLName.make("startDate")
    private static let nEndDate = XMLName.make("endDate")
    private static let nValue = XMLName.make("value")
    private static let nKey = XMLName.make("key")
    private static let nBpm = XMLName.make("bpm")
    private static let nTime = XMLName.make("time")

    /// Top-level elements kept whole.
    static let keptElements: Set<String> = ["Workout", "Correlation", "ActivitySummary", "ExportDate"]

    let strings = ByteInterner()
    private let batchSize: Int
    private let emit: (ParseBatch) -> Void
    /// Records at or below this ordinal were stored by an earlier, interrupted run.
    private let skipThrough: Int

    private var batch = ParseBatch()
    private var depth = 0
    private(set) var ordinal = 0
    private(set) var invalidRecords = 0
    private(set) var otherElements: [String: Int] = [:]

    // Current record
    private var inRecord = false
    private var recordDepth = 0
    private var record = ParsedRecord()
    private var meta: [UInt8] = []
    private var metaCount = 0
    private var beats: [UInt8] = []
    private var beatCount = 0

    // Current kept element
    private var stack: [XMLElementNode] = []

    private let numberBuffer = UnsafeMutablePointer<CChar>.allocate(capacity: 64)

    init(skipThrough: Int = 0, batchSize: Int = 20_000, emit: @escaping (ParseBatch) -> Void) {
        self.skipThrough = skipThrough
        self.batchSize = batchSize
        self.emit = emit
        meta.reserveCapacity(4096)
    }

    deinit { numberBuffer.deallocate() }

    func flush() {
        batch.newStrings = strings.takeNew()
        batch.lastOrdinal = ordinal
        if !batch.isEmpty || batch.lastOrdinal > 0 {
            emit(batch)
        }
        batch = ParseBatch()
    }

    // MARK: SAX

    func startElement(_ name: UnsafePointer<UInt8>, _ a: SAXAttributes) {
        depth += 1
        if !stack.isEmpty || (depth == 2 && !XMLName.eq(name, Self.nRecord)) {
            captureStart(name, a)
        }
        if XMLName.eq(name, Self.nRecord) {
            startRecord(a)
        } else if inRecord {
            if XMLName.eq(name, Self.nMetadataEntry) {
                addMetadata(a)
            } else if XMLName.eq(name, Self.nBeat) {
                addBeat(a)
            }
        }
    }

    func endElement(_ name: UnsafePointer<UInt8>) {
        if inRecord && depth == recordDepth {
            finishRecord()
        }
        if !stack.isEmpty {
            let node = stack.removeLast()
            if let parent = stack.last {
                parent.children.append(node)
            } else {
                finishKept(node)
            }
        }
        depth -= 1
    }

    func characters(_ bytes: UnsafePointer<UInt8>, _ count: Int) {}

    // MARK: Records

    @inline(__always)
    private func startRecord(_ a: SAXAttributes) {
        inRecord = true
        recordDepth = depth
        record = ParsedRecord()
        meta.removeAll(keepingCapacity: true)
        metaCount = 0
        beats.removeAll(keepingCapacity: true)
        beatCount = 0
        var haveStart = false, haveEnd = false
        for i in 0..<a.count {
            let n = a.name(i)
            let (p, len) = a.value(i)
            switch n[0] {
            case UInt8(ascii: "t") where XMLName.eq(n, Self.nType):
                record.measure = strings.intern(p, len)
            case UInt8(ascii: "s"):
                if XMLName.eq(n, Self.nSourceName) {
                    record.source = strings.intern(p, len)
                } else if XMLName.eq(n, Self.nStartDate), let d = ExportDate.parse(p, len) {
                    record.start = d.seconds; record.tzOffset = d.offset; haveStart = true
                } else if XMLName.eq(n, Self.nSourceVersion) {
                    record.version = strings.intern(p, len)
                }
            case UInt8(ascii: "e") where XMLName.eq(n, Self.nEndDate):
                if let d = ExportDate.parse(p, len) { record.end = d.seconds; haveEnd = true }
            case UInt8(ascii: "c") where XMLName.eq(n, Self.nCreationDate):
                if let d = ExportDate.parse(p, len) { record.created = d.seconds }
            case UInt8(ascii: "u") where XMLName.eq(n, Self.nUnit):
                record.unit = strings.intern(p, len)
            case UInt8(ascii: "d") where XMLName.eq(n, Self.nDevice):
                record.device = internDevice(p, len)
            case UInt8(ascii: "v") where XMLName.eq(n, Self.nValue):
                setValue(p, len)
            default:
                break
            }
        }
        if record.measure < 0 || record.source < 0 || !haveStart || !haveEnd {
            record.valid = false
        }
    }

    @inline(__always)
    private func setValue(_ p: UnsafePointer<UInt8>, _ len: Int) {
        if len > 0 && len < 63 {
            memcpy(numberBuffer, p, len)
            numberBuffer[len] = 0
            var endPtr: UnsafeMutablePointer<CChar>?
            let v = strtod(numberBuffer, &endPtr)
            if let endPtr, endPtr == numberBuffer + len, v.isFinite {
                record.number = v
                record.text = -1
                return
            }
        }
        record.text = strings.intern(p, len)
    }

    /// "<<HKDevice: 0x76efbdf240>, name:Body Comp, ...>" -> "name:Body Comp, ..."
    /// The memory address differs on every record, so it is dropped before interning.
    private func internDevice(_ p: UnsafePointer<UInt8>, _ len: Int) -> Int32 {
        var start = 0
        var end = len
        if len > 12, p[0] == UInt8(ascii: "<"), p[1] == UInt8(ascii: "<") {
            var i = 2
            while i + 1 < len {
                if p[i] == UInt8(ascii: ">") {
                    start = i + 1
                    while start < len, p[start] == UInt8(ascii: ",") || p[start] == UInt8(ascii: " ") { start += 1 }
                    break
                }
                i += 1
            }
            if end > start, p[end - 1] == UInt8(ascii: ">") { end -= 1 }
        }
        return strings.intern(p + start, end - start)
    }

    private func addMetadata(_ a: SAXAttributes) {
        var key: (UnsafePointer<UInt8>, Int)?
        var value: (UnsafePointer<UInt8>, Int)?
        for i in 0..<a.count {
            if XMLName.eq(a.name(i), Self.nKey) { key = a.value(i) } else if XMLName.eq(a.name(i), Self.nValue) { value = a.value(i) }
        }
        guard let key else { return }
        meta.append(metaCount == 0 ? UInt8(ascii: "{") : UInt8(ascii: ","))
        appendJSONString(&meta, key.0, key.1)
        meta.append(UInt8(ascii: ":"))
        if let value { appendJSONString(&meta, value.0, value.1) } else { meta.append(contentsOf: Array("\"\"".utf8)) }
        metaCount += 1
    }

    private func addBeat(_ a: SAXAttributes) {
        var bpm: (UnsafePointer<UInt8>, Int)?
        var time: (UnsafePointer<UInt8>, Int)?
        for i in 0..<a.count {
            if XMLName.eq(a.name(i), Self.nBpm) { bpm = a.value(i) } else if XMLName.eq(a.name(i), Self.nTime) { time = a.value(i) }
        }
        beats.append(beatCount == 0 ? UInt8(ascii: "[") : UInt8(ascii: ","))
        beats.append(UInt8(ascii: "["))
        if let bpm { appendJSONString(&beats, bpm.0, bpm.1) } else { beats.append(contentsOf: Array("\"\"".utf8)) }
        beats.append(UInt8(ascii: ","))
        if let time { appendJSONString(&beats, time.0, time.1) } else { beats.append(contentsOf: Array("\"\"".utf8)) }
        beats.append(UInt8(ascii: "]"))
        beatCount += 1
    }

    @inline(__always)
    private func finishRecord() {
        inRecord = false
        ordinal += 1
        guard record.valid else { invalidRecords += 1; return }
        guard ordinal > skipThrough else { return }
        if beatCount > 0 {
            beats.append(UInt8(ascii: "]"))
            meta.append(metaCount == 0 ? UInt8(ascii: "{") : UInt8(ascii: ","))
            meta.append(contentsOf: Array("\"_beats\":".utf8))
            meta.append(contentsOf: beats)
            metaCount += 1
        }
        if metaCount > 0 {
            meta.append(UInt8(ascii: "}"))
            record.metadata = String(decoding: meta, as: UTF8.self)
        }
        record.ordinal = ordinal
        batch.records.append(record)
        if batch.records.count >= batchSize { flush() }
    }

    // MARK: Kept elements

    private func captureStart(_ name: UnsafePointer<UInt8>, _ a: SAXAttributes) {
        let nameString = String(cString: name)
        if stack.isEmpty && !Self.keptElements.contains(nameString) {
            // Not kept: count it once at top level and ignore its children.
            if depth == 2 { otherElements[nameString, default: 0] += 1 }
            return
        }
        var attrs: [(String, String)] = []
        attrs.reserveCapacity(a.count)
        for i in 0..<a.count { attrs.append((a.nameString(i), a.string(i))) }
        stack.append(XMLElementNode(name: nameString, attributes: attrs))
    }

    private func finishKept(_ node: XMLElementNode) {
        batch.elements.append(node)
        // Strings the writer will look up by name are interned here so ids stay in one table.
        if let t = node["type"] { _ = strings.intern(t) }
        if batch.elements.count >= 2_000 { flush() }
    }
}

@inline(__always)
func appendJSONString(_ out: inout [UInt8], _ p: UnsafePointer<UInt8>, _ n: Int) {
    out.append(UInt8(ascii: "\""))
    for i in 0..<n {
        let c = p[i]
        switch c {
        case UInt8(ascii: "\""): out.append(UInt8(ascii: "\\")); out.append(c)
        case UInt8(ascii: "\\"): out.append(UInt8(ascii: "\\")); out.append(c)
        case 0x0A: out.append(UInt8(ascii: "\\")); out.append(UInt8(ascii: "n"))
        case 0x0D: out.append(UInt8(ascii: "\\")); out.append(UInt8(ascii: "r"))
        case 0x09: out.append(UInt8(ascii: "\\")); out.append(UInt8(ascii: "t"))
        case 0..<0x20:
            let hex = Array("0123456789abcdef".utf8)
            out.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "u"), 48, 48, hex[Int(c >> 4)], hex[Int(c & 15)]])
        default: out.append(c)
        }
    }
    out.append(UInt8(ascii: "\""))
}
