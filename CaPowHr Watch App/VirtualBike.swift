import Foundation

// DEBUG only: simulator test tooling (calorie-fix AC23), never shipped.
#if DEBUG

/// Fake bike settings for testing in the simulator, which has no Bluetooth.
/// Read from `UserDefaults`, so launch arguments work, e.g.
/// `-virtualBikeWatts 150 -virtualBikeCadence 90 -virtualBikeSpeedMps 8.5`.
/// Only DEBUG builds ever act on it (`WorkoutManager`'s virtual bike driver).
/// See docs/specs/calorie-fix.md AC18–AC19.
struct VirtualBikeConfig {
    static let wattsKey = "virtualBikeWatts"
    static let cadenceKey = "virtualBikeCadence"
    static let speedKey = "virtualBikeSpeedMps"

    static let defaultCadenceRpm: Double = 85
    static let defaultSpeedMps: Double = 8

    let watts: Double
    let cadenceRpm: Double
    let speedMps: Double

    /// Off unless a positive wattage is configured.
    var isEnabled: Bool { watts > 0 }

    init(defaults: UserDefaults = .standard) {
        watts = defaults.double(forKey: Self.wattsKey)
        cadenceRpm = defaults.object(forKey: Self.cadenceKey) == nil
            ? Self.defaultCadenceRpm
            : defaults.double(forKey: Self.cadenceKey)
        speedMps = defaults.object(forKey: Self.speedKey) == nil
            ? Self.defaultSpeedMps
            : defaults.double(forKey: Self.speedKey)
    }
}

/// Debug-only scripted ride, so a simulator run needs no tapping: start an
/// Indoor Cycle, optionally pause and resume once, then stop and save.
/// Read from launch arguments via `UserDefaults`, e.g.
/// `-virtualBikeWatts 150 -autoRideSeconds 120 -autoPauseAtSeconds 60 -autoPauseSeconds 30`.
/// `autoRideSeconds` is riding time; a pause adds to the elapsed time.
/// Only DEBUG builds act on it. See docs/specs/calorie-fix.md AC23.
struct ScriptedRideConfig {
    static let rideKey = "autoRideSeconds"
    static let pauseAtKey = "autoPauseAtSeconds"
    static let pauseKey = "autoPauseSeconds"
    static let startDelayKey = "autoStartDelaySeconds"

    static let defaultStartDelaySeconds: Double = 5

    let rideSeconds: Double
    let pauseAtSeconds: Double
    let pauseSeconds: Double
    let startDelaySeconds: Double

    var isEnabled: Bool { rideSeconds > 0 }
    /// A pause only happens if it starts inside the ride and lasts a positive time.
    var hasPause: Bool { pauseSeconds > 0 && pauseAtSeconds > 0 && pauseAtSeconds < rideSeconds }
    /// Elapsed seconds from start to Stop.
    var stopAtSeconds: Double { rideSeconds + (hasPause ? pauseSeconds : 0) }

    init(defaults: UserDefaults = .standard) {
        rideSeconds = defaults.double(forKey: Self.rideKey)
        pauseAtSeconds = defaults.double(forKey: Self.pauseAtKey)
        pauseSeconds = defaults.double(forKey: Self.pauseKey)
        startDelaySeconds = defaults.object(forKey: Self.startDelayKey) == nil
            ? Self.defaultStartDelaySeconds
            : defaults.double(forKey: Self.startDelayKey)
    }
}
#endif
