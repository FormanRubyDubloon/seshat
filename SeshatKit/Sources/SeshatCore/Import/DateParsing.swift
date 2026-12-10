import Foundation

/// Fast date reading for the formats in Apple's export, without DateFormatter.
enum ExportDate {
    /// Reads "2026-10-30 11:00:00 +0100" (or "...T...Z"). Returns seconds since 1970 in UTC and the
    /// written offset in minutes.
    @inline(__always)
    static func parse(_ p: UnsafePointer<UInt8>, _ count: Int) -> (seconds: Int64, offset: Int16)? {
        guard count >= 19 else { return nil }
        @inline(__always) func d(_ i: Int) -> Int64? {
            let c = p[i] &- 48
            return c < 10 ? Int64(c) : nil
        }
        guard let y0 = d(0), let y1 = d(1), let y2 = d(2), let y3 = d(3),
              let m0 = d(5), let m1 = d(6), let d0 = d(8), let d1 = d(9),
              let h0 = d(11), let h1 = d(12), let n0 = d(14), let n1 = d(15),
              let s0 = d(17), let s1 = d(18) else { return nil }
        let year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
        let month = m0 * 10 + m1
        let day = d0 * 10 + d1
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        var seconds = daysFromCivil(year, month, day) * 86400
            + (h0 * 10 + h1) * 3600 + (n0 * 10 + n1) * 60 + s0 * 10 + s1

        // Skip fractional seconds if any.
        var i = 19
        if i < count, p[i] == UInt8(ascii: ".") {
            i += 1
            while i < count, p[i] &- 48 < 10 { i += 1 }
        }
        while i < count, p[i] == UInt8(ascii: " ") { i += 1 }
        var offset: Int64 = 0
        if i < count {
            let sign = p[i]
            if sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") {
                // +HHMM or +HH:MM
                var digits: [Int64] = []
                var j = i + 1
                while j < count, digits.count < 4 {
                    if let v = d(j) { digits.append(v) } else if p[j] != UInt8(ascii: ":") { break }
                    j += 1
                }
                if digits.count == 4 {
                    offset = (digits[0] * 10 + digits[1]) * 60 + digits[2] * 10 + digits[3]
                    if sign == UInt8(ascii: "-") { offset = -offset }
                }
            }
        }
        seconds -= offset * 60
        return (seconds, Int16(offset))
    }

    static func parse(_ s: String) -> (seconds: Int64, offset: Int16)? {
        var s = s
        return s.withUTF8 { buf in
            guard let base = buf.baseAddress else { return nil }
            return parse(base, buf.count)
        }
    }

    /// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
    @inline(__always)
    static func daysFromCivil(_ y0: Int64, _ m: Int64, _ d: Int64) -> Int64 {
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (m + 9) % 12
        let doy = (153 * mp + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146097 + doe - 719468
    }
}
