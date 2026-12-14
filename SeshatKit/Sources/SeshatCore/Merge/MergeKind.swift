import Foundation

/// How a metric's sources are merged (section 5 of the second brief).
public enum MergeKind: String, Sendable, CaseIterable {
    /// Steps, energy, distance: each quarter hour counted once, from the highest source in it.
    case total
    /// Sleep, mindful minutes: each moment belongs to the highest source that covers it.
    case stretch
    /// Resting heart rate: the highest source with a value that day.
    case daily
    /// Heart rate, weight: every reading, but in a minute two sources share, the higher one's.
    case readings

    public var title: String {
        switch self {
        case .total: "Running total"
        case .stretch: "Stretch of time"
        case .daily: "Single daily value"
        case .readings: "Readings"
        }
    }

    static let stretches: Set<String> = [
        "HKCategoryTypeIdentifierSleepAnalysis",
        "HKCategoryTypeIdentifierMindfulSession",
    ]
    static let dailyValues: Set<String> = [
        "HKQuantityTypeIdentifierRestingHeartRate",
        "HKQuantityTypeIdentifierWalkingHeartRateAverage",
    ]

    /// The kind for a metric. Running totals are the ones the catalog adds up (steps, energy,
    /// distance, flights, exercise and stand time, time in daylight, nutrition); sleep and mindful
    /// sessions are stretches; resting and walking heart rate are daily values; anything else,
    /// listed or not, is readings.
    public static func of(_ identifier: String) -> MergeKind {
        if stretches.contains(identifier) { return .stretch }
        if dailyValues.contains(identifier) { return .daily }
        if ExtraMetrics.isExtra(identifier) { return .daily }
        if MeasureCatalog.info(for: identifier).kind == .total { return .total }
        return .readings
    }
}

/// The rule for readings. The brief proposed the first, but Apple Health keeps every reading: on
/// checked days the Health app's heart rate range matched keeping every reading, and once its high
/// was a band's reading that the first rule leaves out because the watch read in the same minute.
public enum ReadingsRule: String, Sendable {
    /// Every reading, but where two sources have one in the same minute, only the higher source's.
    case higherSourcePerMinute
    /// Every reading from every used source.
    case keepAll
}
