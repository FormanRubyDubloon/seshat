import Foundation

/// How a measure's records combine over time.
public enum MeasureKind: String, Codable, Sendable {
    /// Each record adds to a running total (steps, energy, distance). Daily values are sums.
    case total
    /// Each record is a reading at a moment or over a stretch (heart rate, weight). Daily values are averages.
    case reading
    /// Each record marks a state or an event with a text value (sleep stages, stand hours).
    case category
    /// A record that groups other records (blood pressure, food).
    case correlation
}

/// Display details for one HealthKit type identifier.
public struct MeasureInfo: Sendable {
    public var name: String
    public var group: String
    public var kind: MeasureKind
}

/// Names, groups and kinds for HealthKit identifiers.
///
/// Identifiers that are not listed still import: their name is made from the
/// identifier and their kind is guessed from its prefix.
public enum MeasureCatalog {
    public static func info(for identifier: String) -> MeasureInfo {
        if let known = table[identifier] { return known }
        return fallback(for: identifier)
    }

    static func fallback(for identifier: String) -> MeasureInfo {
        let (stem, kind): (String, MeasureKind)
        if let r = identifier.range(of: "TypeIdentifier") {
            stem = String(identifier[r.upperBound...])
            let prefix = identifier[..<r.lowerBound]
            switch prefix {
            case "HKCategory": kind = .category
            case "HKCorrelation": kind = .correlation
            default: kind = stem.hasPrefix("Dietary") ? .total : .reading
            }
        } else {
            stem = identifier.hasPrefix("HK") ? String(identifier.dropFirst(2)) : identifier
            kind = .reading
        }
        let group = stem.hasPrefix("Dietary") ? "Nutrition" : "Other"
        var name = stem.hasPrefix("Dietary") ? String(stem.dropFirst("Dietary".count)) : stem
        if name.hasPrefix("Apple") { name = String(name.dropFirst(5)) }
        return MeasureInfo(name: splitWords(name), group: group, kind: kind)
    }

    /// "WalkingStepLength" -> "Walking step length"
    static func splitWords(_ s: String) -> String {
        var words: [String] = []
        var current = ""
        let chars = Array(s)
        for (i, c) in chars.enumerated() {
            let nextIsLower = i + 1 < chars.count && chars[i + 1].isLowercase
            if c.isUppercase, !current.isEmpty, (current.last!.isLowercase || nextIsLower) {
                words.append(current); current = ""
            }
            current.append(c)
        }
        if !current.isEmpty { words.append(current) }
        guard let first = words.first else { return s }
        let rest = words.dropFirst().map { w in w.count > 1 && w.allSatisfy(\.isUppercase) ? w : w.lowercased() }
        return ([first] + rest).joined(separator: " ")
    }

    private static func q(_ id: String) -> String { "HKQuantityTypeIdentifier" + id }
    private static func c(_ id: String) -> String { "HKCategoryTypeIdentifier" + id }

    private static let table: [String: MeasureInfo] = {
        var t: [String: MeasureInfo] = [:]
        func add(_ id: String, _ name: String, _ group: String, _ kind: MeasureKind) {
            t[id] = MeasureInfo(name: name, group: group, kind: kind)
        }
        // Activity
        add(q("StepCount"), "Steps", "Activity", .total)
        add(q("DistanceWalkingRunning"), "Walking and running distance", "Activity", .total)
        add(q("DistanceCycling"), "Cycling distance", "Activity", .total)
        add(q("DistanceSwimming"), "Swimming distance", "Activity", .total)
        add(q("DistanceWheelchair"), "Wheelchair distance", "Activity", .total)
        add(q("DistanceDownhillSnowSports"), "Downhill snow sports distance", "Activity", .total)
        add(q("SwimmingStrokeCount"), "Swimming strokes", "Activity", .total)
        add(q("PushCount"), "Wheelchair pushes", "Activity", .total)
        add(q("ActiveEnergyBurned"), "Active energy", "Activity", .total)
        add(q("BasalEnergyBurned"), "Resting energy", "Activity", .total)
        add(q("FlightsClimbed"), "Flights climbed", "Activity", .total)
        add(q("AppleExerciseTime"), "Exercise minutes", "Activity", .total)
        add(q("AppleMoveTime"), "Move minutes", "Activity", .total)
        add(q("AppleStandTime"), "Stand minutes", "Activity", .total)
        add(c("AppleStandHour"), "Stand hours", "Activity", .category)
        add(q("PhysicalEffort"), "Physical effort", "Activity", .reading)
        add(q("TimeInDaylight"), "Time in daylight", "Activity", .total)
        add(q("VO2Max"), "Cardio fitness (VO₂ max)", "Activity", .reading)
        add(q("WorkoutEffortScore"), "Workout effort", "Activity", .reading)
        add(q("EstimatedWorkoutEffortScore"), "Estimated workout effort", "Activity", .reading)
        add(q("RunningSpeed"), "Running speed", "Activity", .reading)
        add(q("RunningPower"), "Running power", "Activity", .reading)
        add(q("RunningStrideLength"), "Running stride length", "Activity", .reading)
        add(q("RunningVerticalOscillation"), "Running vertical oscillation", "Activity", .reading)
        add(q("RunningGroundContactTime"), "Running ground contact time", "Activity", .reading)
        add(q("CyclingSpeed"), "Cycling speed", "Activity", .reading)
        add(q("CyclingPower"), "Cycling power", "Activity", .reading)
        add(q("CyclingCadence"), "Cycling cadence", "Activity", .reading)
        add(q("CyclingFunctionalThresholdPower"), "Cycling functional threshold power", "Activity", .reading)
        add(q("NikeFuel"), "NikeFuel", "Activity", .total)
        // Heart
        add(q("HeartRate"), "Heart rate", "Heart", .reading)
        add(q("RestingHeartRate"), "Resting heart rate", "Heart", .reading)
        add(q("WalkingHeartRateAverage"), "Walking heart rate average", "Heart", .reading)
        add(q("HeartRateVariabilitySDNN"), "Heart rate variability", "Heart", .reading)
        add(q("HeartRateRecoveryOneMinute"), "Heart rate recovery", "Heart", .reading)
        add(q("AtrialFibrillationBurden"), "AFib history", "Heart", .reading)
        add(q("PeripheralPerfusionIndex"), "Peripheral perfusion index", "Heart", .reading)
        add(q("BloodPressureSystolic"), "Blood pressure, systolic", "Heart", .reading)
        add(q("BloodPressureDiastolic"), "Blood pressure, diastolic", "Heart", .reading)
        add("HKCorrelationTypeIdentifierBloodPressure", "Blood pressure", "Heart", .correlation)
        add(c("HighHeartRateEvent"), "High heart rate notifications", "Heart", .category)
        add(c("LowHeartRateEvent"), "Low heart rate notifications", "Heart", .category)
        add(c("IrregularHeartRhythmEvent"), "Irregular rhythm notifications", "Heart", .category)
        // Respiratory and vitals
        add(q("RespiratoryRate"), "Respiratory rate", "Respiratory", .reading)
        add(q("OxygenSaturation"), "Blood oxygen", "Respiratory", .reading)
        add(q("BodyTemperature"), "Body temperature", "Vitals", .reading)
        add(q("AppleSleepingWristTemperature"), "Wrist temperature", "Vitals", .reading)
        add(q("BloodGlucose"), "Blood glucose", "Vitals", .reading)
        // Body
        add(q("BodyMass"), "Weight", "Body", .reading)
        add(q("BodyMassIndex"), "Body mass index", "Body", .reading)
        add(q("BodyFatPercentage"), "Body fat percentage", "Body", .reading)
        add(q("LeanBodyMass"), "Lean body mass", "Body", .reading)
        add(q("Height"), "Height", "Body", .reading)
        add(q("WaistCircumference"), "Waist circumference", "Body", .reading)
        // Mobility
        add(q("WalkingSpeed"), "Walking speed", "Mobility", .reading)
        add(q("WalkingStepLength"), "Walking step length", "Mobility", .reading)
        add(q("WalkingDoubleSupportPercentage"), "Double support time", "Mobility", .reading)
        add(q("WalkingAsymmetryPercentage"), "Walking asymmetry", "Mobility", .reading)
        add(q("AppleWalkingSteadiness"), "Walking steadiness", "Mobility", .reading)
        add(q("StairAscentSpeed"), "Stair speed, up", "Mobility", .reading)
        add(q("StairDescentSpeed"), "Stair speed, down", "Mobility", .reading)
        add(q("SixMinuteWalkTestDistance"), "Six-minute walk", "Mobility", .reading)
        // Sleep
        add(c("SleepAnalysis"), "Sleep", "Sleep", .category)
        add("HKDataTypeSleepDurationGoal", "Sleep goal", "Sleep", .reading)
        add(q("AppleSleepingBreathingDisturbances"), "Breathing disturbances", "Sleep", .reading)
        // Hearing
        add(q("EnvironmentalAudioExposure"), "Environmental sound levels", "Hearing", .reading)
        add(q("HeadphoneAudioExposure"), "Headphone audio levels", "Hearing", .reading)
        add(q("EnvironmentalSoundReduction"), "Environmental sound reduction", "Hearing", .reading)
        add(c("AudioExposureEvent"), "Noise notifications", "Hearing", .category)
        add(c("HeadphoneAudioExposureEvent"), "Headphone notifications", "Hearing", .category)
        // Mindfulness and other events
        add(c("MindfulSession"), "Mindful minutes", "Mindfulness", .category)
        // From the State of Mind feed: each entry's rating, from -1 (very unpleasant) to 1 (very pleasant).
        add(MindImporter.identifier, "Mood", "Mindfulness", .reading)
        add(c("HandwashingEvent"), "Handwashing", "Other", .category)
        add(c("ToothbrushingEvent"), "Toothbrushing", "Other", .category)
        add("HKCorrelationTypeIdentifierFood", "Food", "Nutrition", .correlation)
        // Nutrition: everything Dietary* is a total; give the common ones nicer names.
        add(q("DietaryEnergyConsumed"), "Dietary energy", "Nutrition", .total)
        add(q("DietaryFatTotal"), "Total fat", "Nutrition", .total)
        add(q("DietaryFatSaturated"), "Saturated fat", "Nutrition", .total)
        add(q("DietaryFatMonounsaturated"), "Monounsaturated fat", "Nutrition", .total)
        add(q("DietaryFatPolyunsaturated"), "Polyunsaturated fat", "Nutrition", .total)
        add(q("DietaryWater"), "Water", "Nutrition", .total)
        add(q("DietaryCaffeine"), "Caffeine", "Nutrition", .total)
        add(q("NumberOfAlcoholicBeverages"), "Alcoholic drinks", "Nutrition", .total)
        return t
    }()
}
