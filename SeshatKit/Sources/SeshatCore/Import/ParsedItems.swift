import Foundation

/// One `<Record>` from export.xml. Repeated text (type, source, unit, device, version and
/// category values) is held as an index into the import's string table.
struct ParsedRecord {
    var measure: Int32 = -1
    var source: Int32 = -1
    var version: Int32 = -1
    var device: Int32 = -1
    var unit: Int32 = -1
    var start: Int64 = 0
    var end: Int64 = 0
    var created: Int64 = .min
    var tzOffset: Int16 = 0
    /// The numeric value, used when `text` is -1.
    var number: Double = 0
    /// The string-table index of a text value, or -1 for a numeric one. Index 0 is "".
    var text: Int32 = 0
    var metadata: String?
    /// Position of the record in the file, counted from 1.
    var ordinal: Int = 0
    var valid = true
}

/// A whole element kept as a small tree (workouts, correlations, activity summaries).
final class XMLElementNode {
    let name: String
    var attributes: [(String, String)]
    var children: [XMLElementNode] = []

    init(name: String, attributes: [(String, String)]) {
        self.name = name
        self.attributes = attributes
    }

    subscript(_ key: String) -> String? { attributes.first { $0.0 == key }?.1 }

    /// {"name": ..., "attributes": {...}, "children": [...]}, with MetadataEntry children folded
    /// into a "metadata" object.
    func jsonObject() -> [String: Any] {
        var out: [String: Any] = ["element": name]
        var attrs: [String: String] = [:]
        for (k, v) in attributes { attrs[k] = v }
        if !attrs.isEmpty { out["attributes"] = attrs }
        var metadata: [String: String] = [:]
        var rest: [[String: Any]] = []
        for child in children {
            if child.name == "MetadataEntry", let k = child["key"] {
                metadata[k] = child["value"] ?? ""
            } else {
                rest.append(child.jsonObject())
            }
        }
        if !metadata.isEmpty { out["metadata"] = metadata }
        if !rest.isEmpty { out["children"] = rest }
        return out
    }

    func jsonString() -> String {
        let data = (try? JSONSerialization.data(withJSONObject: jsonObject(), options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// What the readers hand to the database writer.
final class ParseBatch {
    /// Strings added to the string table since the previous batch, in index order.
    var newStrings: [String] = []
    var records: [ParsedRecord] = []
    var elements: [XMLElementNode] = []
    var routes: [ParsedRoute] = []
    var ecgs: [ParsedECG] = []
    /// The ordinal of the last record parsed when this batch was cut.
    var lastOrdinal = 0

    init() { records.reserveCapacity(20_000) }
    var isEmpty: Bool { newStrings.isEmpty && records.isEmpty && elements.isEmpty && routes.isEmpty && ecgs.isEmpty }
}

struct RoutePoint {
    var time: Double
    var lat: Double
    var lon: Double
    var ele: Double?
    var speed: Double?
    var course: Double?
    var hAcc: Double?
    var vAcc: Double?
}

struct ParsedRoute {
    var file: String
    var points: [RoutePoint]
}

struct ParsedECG {
    var file: String
    var recordedAt: Int64
    var header: [String: String]
    var samples: [Float]
}
