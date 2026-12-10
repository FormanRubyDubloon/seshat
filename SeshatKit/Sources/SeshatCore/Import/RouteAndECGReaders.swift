import Foundation

/// Reads one workout route (GPX) with the same streaming parser.
final class GPXReader: SAXHandler {
    private static let nTrkpt = XMLName.make("trkpt")
    private static let nLat = XMLName.make("lat")
    private static let nLon = XMLName.make("lon")

    private(set) var points: [RoutePoint] = []
    private var current: RoutePoint?
    private var field: String?
    private var text: [UInt8] = []

    func startElement(_ name: UnsafePointer<UInt8>, _ a: SAXAttributes) {
        if XMLName.eq(name, Self.nTrkpt) {
            var lat = Double.nan, lon = Double.nan
            for i in 0..<a.count {
                if XMLName.eq(a.name(i), Self.nLat) { lat = Double(a.string(i)) ?? .nan }
                if XMLName.eq(a.name(i), Self.nLon) { lon = Double(a.string(i)) ?? .nan }
            }
            current = RoutePoint(time: .nan, lat: lat, lon: lon)
        } else if current != nil {
            field = String(cString: name)
            text.removeAll(keepingCapacity: true)
        }
    }

    func characters(_ bytes: UnsafePointer<UInt8>, _ count: Int) {
        if field != nil { text.append(contentsOf: UnsafeBufferPointer(start: bytes, count: count)) }
    }

    func endElement(_ name: UnsafePointer<UInt8>) {
        if XMLName.eq(name, Self.nTrkpt) {
            if let p = current, p.lat.isFinite, p.lon.isFinite, p.time.isFinite { points.append(p) }
            current = nil
            field = nil
            return
        }
        guard let f = field, current != nil else { return }
        let s = String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        switch f {
        case "time":
            if let d = ExportDate.parse(s) { current!.time = Double(d.seconds) + fraction(of: s) }
        case "ele": current!.ele = Double(s)
        case "speed": current!.speed = Double(s)
        case "course": current!.course = Double(s)
        case "hAcc": current!.hAcc = Double(s)
        case "vAcc": current!.vAcc = Double(s)
        default: break
        }
        field = nil
    }

    private func fraction(of s: String) -> Double {
        guard let dot = s.firstIndex(of: ".") else { return 0 }
        let digits = s[s.index(after: dot)...].prefix { $0.isNumber }
        return Double("0." + digits) ?? 0
    }

    static func read(_ data: Data, file: String) -> ParsedRoute {
        let reader = GPXReader()
        let parser = SAXPushParser(handler: reader, wantsCharacters: true)
        parser.feed(data)
        parser.finish()
        return ParsedRoute(file: file, points: reader.points)
    }
}

/// Reads one ECG CSV: a block of "Key,Value" header lines, then one sample per line.
enum ECGReader {
    static func read(_ data: Data, file: String) -> ParsedECG? {
        let text = String(decoding: data, as: UTF8.self)
        var header: [String: String] = [:]
        var samples: [Float] = []
        samples.reserveCapacity(16_000)
        for rawLine in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if let v = Float(line) {
                samples.append(v)
            } else if let comma = line.firstIndex(of: ",") {
                let key = String(line[..<comma])
                var value = String(line[line.index(after: comma)...])
                if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
                header[key] = value
            }
        }
        // The file carries the person's name and date of birth. Neither is needed, so neither is stored.
        header["Name"] = nil
        header["Date of Birth"] = nil
        guard let recorded = header["Recorded Date"].flatMap(ExportDate.parse) else { return nil }
        return ParsedECG(file: file, recordedAt: recorded.seconds, header: header, samples: samples)
    }
}
