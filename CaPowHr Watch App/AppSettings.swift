import Foundation
import WidgetKit

enum DistanceUnit: String, CaseIterable, Identifiable {
    case miles
    case kilometers

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .miles: return "Miles"
        case .kilometers: return "Kilometers"
        }
    }

    var shortLabel: String {
        switch self {
        case .miles: return "mi"
        case .kilometers: return "km"
        }
    }
}

/// Who writes `activeEnergyBurned` for a workout.
enum CalorieSource: String, CaseIterable, Identifiable {
    /// Apple's heart-rate-informed estimate, collected by `HKLiveWorkoutDataSource`.
    /// This is what the Move ring shows live, so it is the default.
    case appleWatch
    /// The machine's FTMS Expended Energy counter, written by CaPowHr.
    case equipment

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .appleWatch: return "Apple Watch"
        case .equipment: return "Equipment"
        }
    }

    var explanation: String {
        switch self {
        case .appleWatch:
            return "Uses your heart rate. Matches the Move ring."
        case .equipment:
            return "Uses the machine's own counter, which often reads low."
        }
    }
}

enum WorkoutSaveMode: String, CaseIterable, Identifiable {
    case askEveryTime
    case autoSave

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .askEveryTime: return "Ask Every Time"
        case .autoSave: return "Auto-save to Health"
        }
    }
}

enum AppSettings {
    /// App Group shared with the complications extension (a separate process with
    /// its own UserDefaults domain — anything the complication needs must go here).
    /// Comes from the build (Config/Identity.xcconfig → Info.plist); nil only if
    /// the build didn't set it, which loses the complication mirror, nothing else.
    static let appGroupIdentifier: String? = AppIdentity.appGroup(in: Bundle.main.infoDictionary)
    static let sharedDefaults = appGroupIdentifier.flatMap { UserDefaults(suiteName: $0) }

    static let heartRateSourceKey = "heartRateSource"
    static let distanceUnitKey = "distanceUnit"
    static let workoutSaveModeKey = "workoutSaveMode"
    static let stravaSyncEnabledKey = "stravaSyncEnabled"
    static let lastWorkoutTypeKey = "lastWorkoutType"
    static let fitExportEnabledKey = "fitExportEnabled"
    static let calorieSourceKey = "calorieSource"

    static var distanceUnit: DistanceUnit {
        get {
            let raw = UserDefaults.standard.string(forKey: distanceUnitKey) ?? DistanceUnit.miles.rawValue
            return DistanceUnit(rawValue: raw) ?? .miles
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: distanceUnitKey)
        }
    }

    static var calorieSource: CalorieSource {
        get {
            let raw = UserDefaults.standard.string(forKey: calorieSourceKey) ?? CalorieSource.appleWatch.rawValue
            return CalorieSource(rawValue: raw) ?? .appleWatch
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: calorieSourceKey)
        }
    }

    static var workoutSaveMode: WorkoutSaveMode {
        get {
            let raw = UserDefaults.standard.string(forKey: workoutSaveModeKey) ?? WorkoutSaveMode.askEveryTime.rawValue
            return WorkoutSaveMode(rawValue: raw) ?? .askEveryTime
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: workoutSaveModeKey)
        }
    }

    static var lastWorkoutType: WorkoutType {
        get {
            let raw = UserDefaults.standard.string(forKey: lastWorkoutTypeKey) ?? WorkoutType.indoorCycle.rawValue
            return WorkoutType(rawValue: raw) ?? .indoorCycle
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: lastWorkoutTypeKey)
            // Mirror into the App Group and refresh the complication so its
            // quick-start button tracks the last workout type.
            sharedDefaults?.set(newValue.rawValue, forKey: lastWorkoutTypeKey)
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

}

extension WorkoutType {
    var rawValue: String {
        switch self {
        case .indoorCycle: return "indoorCycle"
        case .indoorRun: return "indoorRun"
        case .indoorWalk: return "indoorWalk"
        case .indoorRow: return "indoorRow"
        }
    }

    init?(rawValue: String) {
        switch rawValue {
        case "indoorCycle": self = .indoorCycle
        case "indoorRun": self = .indoorRun
        case "indoorWalk": self = .indoorWalk
        case "indoorRow": self = .indoorRow
        default: return nil
        }
    }

    var displayName: String {
        switch self {
        case .indoorCycle: return "Ride"
        case .indoorRun: return "Run"
        case .indoorWalk: return "Walk"
        case .indoorRow: return "Row"
        }
    }

    var startButtonTitle: String {
        switch self {
        case .indoorCycle: return "Start Ride"
        case .indoorRun: return "Start Run"
        case .indoorWalk: return "Start Walk"
        case .indoorRow: return "Start Row"
        }
    }
}
