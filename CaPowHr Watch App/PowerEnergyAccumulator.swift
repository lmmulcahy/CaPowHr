import Foundation
#if DEBUG
import os
#endif

/// A span of booked energy, ready to write as one `activeEnergyBurned` sample.
struct EnergyInterval: Equatable {
    let start: Date
    let end: Date
    let kcal: Double
}

/// Integrates reported power (watts) into metabolic kcal for the saved workout.
/// See docs/specs/calorie-fix.md AC4–AC8.
///
/// Each stretch between two readings is booked at the watts reported at its
/// start (hold-last-value). Stretches longer than `maxGap` are a sensor dropout
/// and aren't booked. Booked energy is handed out as `EnergyInterval`s once at
/// least `flushInterval` is pending, or on `flush(at:)`. Intervals never overlap,
/// are contiguous except across a dropout or `rebaseline()`, and never carry 0 kcal.
struct PowerEnergyAccumulator {
    /// Joules of mechanical work per metabolic kcal. Cycling gross efficiency is
    /// ~24%, so 1 kJ at the pedals costs about 1 kcal (1 kJ / 0.24 = 4.18 kJ).
    /// Dividing by 4184 instead would count mechanical work only, ~4x too low.
    static let joulesPerKcal: Double = 1004.0
    /// Gaps between readings longer than this are a dropout and aren't booked.
    static let maxGap: TimeInterval = 5
    /// Pending energy is emitted as an interval once it spans at least this long.
    static let flushInterval: TimeInterval = 5

    /// Everything booked since the last `reset()`, emitted or still pending.
    private(set) var totalKcal: Double = 0

    private var lastReadingTime: Date?
    private var lastWatts: Double = 0
    private var pendingStart: Date?
    private var pendingEnd: Date?
    private var pendingKcal: Double = 0

    /// Feed in a power reading. Returns an interval to write, if one is due.
    mutating func record(watts: Double, at time: Date) -> EnergyInterval? {
        let watts = max(0, watts)

        guard let last = lastReadingTime else {
            // Start of a segment (first reading, or first after a rebaseline): this
            // reading is only a baseline. Hand out anything left from before.
            let carried = takePending()
            startSegment(at: time, watts: watts)
            return carried
        }

        let dt = time.timeIntervalSince(last)
        guard dt > 0 else {
            // Duplicate or out-of-order timestamp: book nothing, keep the timeline.
            if dt == 0 { lastWatts = watts }
            return nil
        }

        guard dt <= Self.maxGap else {
            // Sensor dropout: don't book the gap; restart counting from here.
            let carried = takePending()
            startSegment(at: time, watts: watts)
            return carried
        }

        book(kcal: lastWatts * dt / Self.joulesPerKcal, until: time)
        lastReadingTime = time
        lastWatts = watts

        if let start = pendingStart, let end = pendingEnd,
           end.timeIntervalSince(start) >= Self.flushInterval {
            return takePending()
        }
        return nil
    }

    /// Book up to `time` (at the last reported watts, unless that would span a
    /// dropout) and hand out everything pending. Nil if nothing is pending.
    mutating func flush(at time: Date) -> EnergyInterval? {
        if let last = lastReadingTime {
            let dt = time.timeIntervalSince(last)
            if dt > 0 && dt <= Self.maxGap {
                book(kcal: lastWatts * dt / Self.joulesPerKcal, until: time)
                lastReadingTime = time
            }
        }
        return takePending()
    }

    /// Don't book the time since the last reading (used across a pause). Energy
    /// already booked is kept and handed out by the next `record` or `flush`.
    mutating func rebaseline() {
        lastReadingTime = nil
    }

    /// Return to the start-of-workout state.
    mutating func reset() {
        totalKcal = 0
        lastReadingTime = nil
        lastWatts = 0
        pendingStart = nil
        pendingEnd = nil
        pendingKcal = 0
    }

    // MARK: - Private

    private mutating func startSegment(at time: Date, watts: Double) {
        lastReadingTime = time
        lastWatts = watts
        pendingStart = time
        pendingEnd = time
        pendingKcal = 0
    }

    private mutating func book(kcal: Double, until time: Date) {
        if pendingStart == nil { pendingStart = lastReadingTime }
        pendingEnd = time
        pendingKcal += kcal
        totalKcal += kcal
    }

    /// The pending span as an interval (nil if it holds no energy). The next
    /// pending span starts where this one ended.
    private mutating func takePending() -> EnergyInterval? {
        defer {
            pendingStart = pendingEnd
            pendingKcal = 0
        }
        guard let start = pendingStart, let end = pendingEnd, end > start, pendingKcal > 0 else {
            return nil
        }
        return EnergyInterval(start: start, end: end, kcal: pendingKcal)
    }
}

#if DEBUG
/// Debug-only energy logging (AC20). Stream with:
/// `log stream --predicate 'subsystem == "capowhr" AND category == "energy"'`
enum EnergyDebugLog {
    static let logger = Logger(subsystem: "capowhr", category: "energy")
}
#endif
