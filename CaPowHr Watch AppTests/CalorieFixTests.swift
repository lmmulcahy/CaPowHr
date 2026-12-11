//
//  CalorieFixTests.swift
//  CaPowHr Watch AppTests
//
//  Acceptance tests for docs/specs/calorie-fix.md (pure types only).
//  AC12–AC17 and AC19–AC22 are wiring, simulator or device checks.
//

import Testing
import Foundation
@testable import CaPowHr_Watch_App

struct CalorieFixTests {

    // MARK: - Helpers

    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func at(_ seconds: TimeInterval) -> Date {
        t0.addingTimeInterval(seconds)
    }

    /// Feeds (secondsFromStart, watts) readings and collects every emitted interval,
    /// including a final flush at `flushAt` when given.
    private func run(
        _ accumulator: inout PowerEnergyAccumulator,
        _ readings: [(TimeInterval, Double)],
        flushAt: TimeInterval? = nil
    ) -> [EnergyInterval] {
        var intervals: [EnergyInterval] = []
        for (seconds, watts) in readings {
            if let interval = accumulator.record(watts: watts, at: at(seconds)) {
                intervals.append(interval)
            }
        }
        if let flushAt, let interval = accumulator.flush(at: at(flushAt)) {
            intervals.append(interval)
        }
        return intervals
    }

    private func kcal(_ watts: Double, seconds: Double) -> Double {
        watts * seconds / 1004.0
    }

    // MARK: - Calorie source setting (AC1–AC3)

    @Test("AC1: power is a new case; existing raw values are unchanged")
    func ac1_rawValues() {
        #expect(CalorieSource.power.rawValue == "power")
        #expect(CalorieSource.power.displayName == "Power")
        #expect(CalorieSource(rawValue: "appleWatch") == .appleWatch)
        #expect(CalorieSource(rawValue: "equipment") == .equipment)
        #expect(CalorieSource(rawValue: "power") == .power)
        #expect(CalorieSource.allCases.count == 3)
    }

    @Test("AC2: unset or unknown stored value resolves to power; explicit choices are kept")
    func ac2_defaultResolution() {
        #expect(CalorieSource.resolve(storedRawValue: nil) == .power)
        #expect(CalorieSource.resolve(storedRawValue: "garbage") == .power)
        #expect(CalorieSource.resolve(storedRawValue: "appleWatch") == .appleWatch)
        #expect(CalorieSource.resolve(storedRawValue: "equipment") == .equipment)
        #expect(CalorieSource.resolve(storedRawValue: "power") == .power)
    }

    @Test("AC3: settings explanations are accurate")
    func ac3_explanations() {
        #expect(CalorieSource.power.explanation == "Uses the bike's watts. Best for indoor cycling.")
        #expect(CalorieSource.appleWatch.explanation == "Apple's estimate. Can read near zero on an indoor bike.")
        #expect(CalorieSource.equipment.explanation == "Uses the machine's own counter, which often reads low.")
    }

    // MARK: - Power energy maths (AC4–AC8)

    @Test("AC4: 150 W for 180 s books 150 × 180 / 1004 kcal")
    func ac4_constantPower() {
        var acc = PowerEnergyAccumulator()
        let readings = (0...180).map { (TimeInterval($0), 150.0) }
        let intervals = run(&acc, readings, flushAt: 180)

        let expected = kcal(150, seconds: 180)   // 26.892…
        let booked = intervals.reduce(0) { $0 + $1.kcal }
        #expect(abs(booked - expected) < 0.01)
        #expect(abs(acc.totalKcal - expected) < 0.01)
    }

    @Test("AC5: each interval uses the watts reported before it; 0 W books nothing")
    func ac5_holdLastValueAndZeroWatts() {
        var acc = PowerEnergyAccumulator()
        let intervals = run(&acc, [(0, 100), (1, 200), (2, 0), (3, 0), (4, 0)], flushAt: 4)

        // [0,1] at 100 W, [1,2] at 200 W, [2,4] at 0 W.
        let expected = kcal(100, seconds: 1) + kcal(200, seconds: 1)
        let booked = intervals.reduce(0) { $0 + $1.kcal }
        #expect(abs(booked - expected) < 1e-9)
        #expect(abs(acc.totalKcal - expected) < 1e-9)
        #expect(intervals.allSatisfy { $0.kcal > 0 })
    }

    @Test("AC6: a gap over 5 s between readings is not booked")
    func ac6_dropoutGapNotBooked() {
        var acc = PowerEnergyAccumulator()
        let intervals = run(&acc, [(0, 150), (1, 150), (10, 150), (11, 150)], flushAt: 11)

        let expected = kcal(150, seconds: 1) + kcal(150, seconds: 1)
        let booked = intervals.reduce(0) { $0 + $1.kcal }
        #expect(abs(booked - expected) < 1e-9)
        // Nothing may cover the dropout.
        for interval in intervals {
            let overlapsGap = interval.start < at(10) && interval.end > at(1)
            #expect(!overlapsGap, "interval \(interval) covers the 1–10 s dropout")
        }
    }

    @Test("AC6: a gap of exactly 5 s is still booked")
    func ac6_fiveSecondGapIsBooked() {
        var acc = PowerEnergyAccumulator()
        let intervals = run(&acc, [(0, 120), (5, 120)], flushAt: 5)
        let booked = intervals.reduce(0) { $0 + $1.kcal }
        #expect(abs(booked - kcal(120, seconds: 5)) < 1e-9)
    }

    @Test("AC7: intervals emit every 5 s, never overlap, and are contiguous")
    func ac7_emissionAndContiguity() {
        var acc = PowerEnergyAccumulator()
        var emitted: [(at: TimeInterval, interval: EnergyInterval)] = []
        for second in 0...12 {
            if let interval = acc.record(watts: 100, at: at(TimeInterval(second))) {
                emitted.append((TimeInterval(second), interval))
            }
        }
        #expect(emitted.map { $0.at } == [5, 10])
        #expect(emitted.first?.interval.start == at(0))
        #expect(emitted.first?.interval.end == at(5))

        let last = acc.flush(at: at(12))
        #expect(last?.start == at(10))
        #expect(last?.end == at(12))

        let all = emitted.map { $0.interval } + [last].compactMap { $0 }
        for (a, b) in zip(all, all.dropFirst()) {
            #expect(a.end == b.start, "intervals must be contiguous: \(a) then \(b)")
        }
        let booked = all.reduce(0) { $0 + $1.kcal }
        #expect(abs(booked - kcal(100, seconds: 12)) < 1e-9)

        // Nothing pending right after a flush.
        #expect(acc.flush(at: at(12)) == nil)
    }

    @Test("AC7: flush with no readings returns nil")
    func ac7_flushWhenEmpty() {
        var acc = PowerEnergyAccumulator()
        #expect(acc.flush(at: at(0)) == nil)
    }

    @Test("AC8: time across a rebaseline is not booked; energy before it is kept")
    func ac8_rebaseline() {
        var acc = PowerEnergyAccumulator()
        var intervals = run(&acc, [(0, 100), (1, 100)])
        acc.rebaseline()
        intervals += run(&acc, [(31, 100), (32, 100)], flushAt: 32)

        let expected = kcal(100, seconds: 1) + kcal(100, seconds: 1)
        let booked = intervals.reduce(0) { $0 + $1.kcal }
        #expect(abs(booked - expected) < 1e-9)
        #expect(abs(acc.totalKcal - expected) < 1e-9)
    }

    @Test("AC8: reset returns to the start-of-workout state")
    func ac8_reset() {
        var acc = PowerEnergyAccumulator()
        _ = run(&acc, [(0, 200), (1, 200), (2, 200)])
        acc.reset()
        #expect(acc.totalKcal == 0)
        #expect(acc.flush(at: at(3)) == nil)
        // First reading after reset is only a baseline.
        #expect(acc.record(watts: 200, at: at(4)) == nil)
        #expect(acc.totalKcal == 0)
    }

    // MARK: - Ownership (AC9–AC11)

    @Test("AC9: under Power, the first reading above 0 W takes ownership")
    func ac9_powerTakesOwnership() {
        var energy = EnergyOwnership(allowsPowerOwnership: true)
        #expect(energy.applyPower(watts: 0) == .ignore)
        #expect(energy.source == .appleEstimate)

        #expect(energy.applyPower(watts: 120) == .takeOwnership)
        #expect(energy.source == .powerEstimate)

        #expect(energy.applyPower(watts: 130) == .ignore)
        #expect(energy.source == .powerEstimate)
    }

    @Test("AC10: under Power, the machine counter never takes ownership")
    func ac10_machineCounterIgnoredUnderPower() {
        var energy = EnergyOwnership(allowsPowerOwnership: true)
        for total in stride(from: 0.0, through: 20.0, by: 1.0) {
            #expect(energy.apply(machineTotalKcal: total) == .ignore)
        }
        #expect(energy.source == .appleEstimate)

        #expect(energy.applyPower(watts: 90) == .takeOwnership)
        for total in stride(from: 21.0, through: 40.0, by: 1.0) {
            #expect(energy.apply(machineTotalKcal: total) == .ignore)
        }
        #expect(energy.source == .powerEstimate)
    }

    @Test("AC10: once power owns energy it never hands back")
    func ac10_noHandBack() {
        var energy = EnergyOwnership(allowsPowerOwnership: true)
        _ = energy.applyPower(watts: 150)
        for _ in 0..<30 {
            #expect(energy.applyPower(watts: 0) == .ignore)
        }
        #expect(energy.source == .powerEstimate)
    }

    @Test("AC10: allowsPowerOwnership survives reset")
    func ac10_flagSurvivesReset() {
        var energy = EnergyOwnership(allowsPowerOwnership: true)
        _ = energy.applyPower(watts: 150)
        energy.reset()
        #expect(energy.source == .appleEstimate)
        #expect(energy.applyPower(watts: 150) == .takeOwnership)
    }

    @Test("AC11: Apple Watch and Equipment never hand ownership to power")
    func ac11_otherSourcesIgnorePower() {
        var apple = EnergyOwnership()
        #expect(apple.applyPower(watts: 200) == .ignore)
        #expect(apple.source == .appleEstimate)

        var equipment = EnergyOwnership(allowsMachineOwnership: true)
        #expect(equipment.applyPower(watts: 200) == .ignore)
        #expect(equipment.source == .appleEstimate)
        // Equipment's own hand-over still works as before.
        #expect(equipment.apply(machineTotalKcal: 10) == .ignore)
        #expect(equipment.apply(machineTotalKcal: 11) == .takeOwnership)
        #expect(equipment.source == .machineReported)
        #expect(equipment.applyPower(watts: 200) == .ignore)
        #expect(equipment.source == .machineReported)
    }

    // MARK: - Virtual bike config (AC18)

    private func defaults(_ values: [String: Any]) -> UserDefaults {
        let suite = "CalorieFixTests.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        for (key, value) in values { store.set(value, forKey: key) }
        return store
    }

    @Test("AC18: absent or non-positive watts disables the virtual bike")
    func ac18_disabled() {
        #expect(VirtualBikeConfig(defaults: defaults([:])).isEnabled == false)
        #expect(VirtualBikeConfig(defaults: defaults(["virtualBikeWatts": 0.0])).isEnabled == false)
        #expect(VirtualBikeConfig(defaults: defaults(["virtualBikeWatts": -50.0])).isEnabled == false)
    }

    @Test("AC18: configured values are read, with cadence and speed defaults")
    func ac18_values() {
        let defaulted = VirtualBikeConfig(defaults: defaults(["virtualBikeWatts": 150.0]))
        #expect(defaulted.isEnabled)
        #expect(defaulted.watts == 150)
        #expect(defaulted.cadenceRpm == 85)
        #expect(defaulted.speedMps == 8)

        let explicit = VirtualBikeConfig(defaults: defaults([
            "virtualBikeWatts": 200.0,
            "virtualBikeCadence": 95.0,
            "virtualBikeSpeedMps": 9.5
        ]))
        #expect(explicit.watts == 200)
        #expect(explicit.cadenceRpm == 95)
        #expect(explicit.speedMps == 9.5)
    }
}
