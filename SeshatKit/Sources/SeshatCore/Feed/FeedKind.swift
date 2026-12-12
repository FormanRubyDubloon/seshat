import Foundation

/// The four Health Auto Export automations (third brief, section 1). Each saves to a folder of its
/// own, because every automation names its files the same way: one file a week, rewritten each day.
public enum FeedKind: String, CaseIterable, Sendable, Identifiable, Codable {
    case records, totals, workouts, mind

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .records: "Records"
        case .totals: "Totals"
        case .workouts: "Workouts"
        case .mind: "State of Mind"
        }
    }

    /// What the automation sends, as Health Auto Export's Data Type names it.
    public var dataType: String {
        switch self {
        case .records, .totals: "Health Metrics"
        case .workouts: "Workouts"
        case .mind: "State of Mind"
        }
    }

    public var carries: String {
        switch self {
        case .records: "Heart rate and other readings, sleep, mindful minutes"
        case .totals: "Steps, energy, distance, flights, stand and exercise time, daylight, by the hour"
        case .workouts: "Each workout, with heart rate and route"
        case .mind: "Mood entries"
        }
    }

    /// Records and Totals keep the app current; the other two are optional.
    public var isNeeded: Bool { self == .records || self == .totals }

    /// Feeds whose files the app imports so far. The others are recognised and checked, and wait
    /// for their importers (third brief, step 5).
    public var isRead: Bool { self == .records || self == .totals }
}

/// What a file turned out to hold, from its contents (never its name).
public enum FileContents: Equatable, Sendable {
    case kind(FeedKind)
    /// A Health Metrics file summarised by day (every row at midnight), or by anything but hours.
    case dailySummary
    /// Not a Health Auto Export file, or one with nothing in it to tell.
    case unknown

    public var title: String {
        switch self {
        case .kind(let k): k == .records || k == .totals ? "a \(k.title.lowercased()) file" : "a \(k.title) file"
        case .dailySummary: "a Health Metrics file summarised by day"
        case .unknown: "not a Health Auto Export file"
        }
    }
}

/// Works out what a Health Auto Export file holds, reading it as a stream: a records file can be
/// tens of megabytes, and only its section names and the times on its rows are needed.
///
/// - A metrics file whose rows all sit exactly on the hour is Totals; if they all sit at midnight
///   it is a daily summary. Any row off the hour makes it Records.
/// - A file with a workouts section and no metrics is Workouts; one with a state of mind section,
///   State of Mind.
public enum FeedFileKind {
    public static func of(_ url: URL) throws -> FileContents {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw CocoaError(.fileReadNoPermission) }
        defer { try? handle.close() }
        var scanner = Scanner()
        var carry = Data()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            var data = carry
            data.append(chunk)
            let used = scanner.scan(data)
            carry = data.suffix(from: data.startIndex + used)
            if scanner.offHour { break }      // Records: nothing further can change the answer
        }
        return scanner.result
    }

    /// Scans for `"key" : "value"` with any spacing, without parsing the JSON.
    struct Scanner {
        var metrics = false, workouts = false, mind = false
        var onHour = 0, atMidnight = 0
        var offHour = false
        var opened = false

        static let sections: [(String, WritableKeyPath<Scanner, Bool>)] = [
            ("metrics", \.metrics), ("workouts", \.workouts),
            ("stateOfMind", \.mind), ("state_of_mind", \.mind), ("stateOfMinds", \.mind),
        ]
        static let timeKeys: Set<String> = ["date", "start", "startDate"]

        var result: FileContents {
            guard opened else { return .unknown }
            if metrics && (onHour > 0 || offHour) {
                if offHour { return .kind(.records) }
                return atMidnight == onHour ? .dailySummary : .kind(.totals)
            }
            if workouts { return .kind(.workouts) }
            if mind { return .kind(.mind) }
            if metrics { return .kind(.records) }    // a metrics section with no rows yet
            return .unknown
        }

        /// Reads every complete `"key" : value` pair in `data` and returns how many bytes it used;
        /// the rest is carried into the next chunk.
        mutating func scan(_ data: Data) -> Int {
            let bytes = [UInt8](data)
            if !opened, let first = bytes.first(where: { !($0 == 32 || $0 == 10 || $0 == 13 || $0 == 9) }) {
                if first != UInt8(ascii: "{") { return bytes.count }
                opened = true
            }
            var i = 0
            var lastSafe = 0
            let quote = UInt8(ascii: "\"")
            while i < bytes.count {
                guard bytes[i] == quote else { i += 1; lastSafe = i; continue }
                // A string: find its end.
                var j = i + 1
                while j < bytes.count && bytes[j] != quote { if bytes[j] == UInt8(ascii: "\\") { j += 1 }; j += 1 }
                guard j < bytes.count else { return lastSafe }
                let key = String(decoding: bytes[(i + 1)..<j], as: UTF8.self)
                // Is it a key? Skip spaces to a colon.
                var k = j + 1
                while k < bytes.count && (bytes[k] == 32 || bytes[k] == 9 || bytes[k] == 10 || bytes[k] == 13) { k += 1 }
                guard k < bytes.count else { return lastSafe }
                if bytes[k] != UInt8(ascii: ":") { i = j + 1; lastSafe = i; continue }
                k += 1
                while k < bytes.count && (bytes[k] == 32 || bytes[k] == 9 || bytes[k] == 10 || bytes[k] == 13) { k += 1 }
                guard k < bytes.count else { return lastSafe }
                if let section = Self.sections.first(where: { $0.0 == key }) {
                    // Only the first section counts: it sits straight under "data". A workout
                    // carries "metrics" of its own further in.
                    if bytes[k] == UInt8(ascii: "["), !(metrics || workouts || mind) { self[keyPath: section.1] = true }
                } else if Self.timeKeys.contains(key) && metrics && bytes[k] == quote {
                    var e = k + 1
                    while e < bytes.count && bytes[e] != quote { e += 1 }
                    guard e < bytes.count else { return lastSafe }
                    note(String(decoding: bytes[(k + 1)..<e], as: UTF8.self))
                    if offHour { return bytes.count }
                    i = e + 1; lastSafe = i; continue
                }
                i = k; lastSafe = i
            }
            return lastSafe
        }

        /// "2026-12-07 08:00:00 +0000": on the hour when minutes and seconds are both zero.
        mutating func note(_ time: String) {
            let t = Array(time.utf8)
            guard t.count >= 19 else { return }
            let mmss = String(decoding: t[14..<19], as: UTF8.self)
            if mmss == "00:00" {
                onHour += 1
                if String(decoding: t[11..<13], as: UTF8.self) == "00" { atMidnight += 1 }
            } else {
                offHour = true
            }
        }
    }
}
