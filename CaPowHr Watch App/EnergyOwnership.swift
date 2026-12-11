import Foundation

/// Who is responsible for the `activeEnergyBurned` samples in the saved workout.
enum EnergySource {
    /// Apple's own estimate, collected by `HKLiveWorkoutDataSource`. Every
    /// workout starts here, and it stays the fallback when nothing else takes
    /// over. For indoor cycling it can collect nothing at all (calorie-fix spec).
    case appleEstimate
    /// The machine's FTMS Expended Energy counter, written by CaPowHr.
    case machineReported
    /// Energy integrated from reported power, written by CaPowHr
    /// (`PowerEnergyAccumulator`). Calorie Source = Power, cycling only.
    case powerEstimate
}

/// Decides who owns `activeEnergyBurned` for a workout, and turns FTMS Expended
/// Energy totals into kcal deltas once the machine has taken ownership.
///
/// A workout starts on `.appleEstimate`. Ownership moves to the machine only once
/// its counter is seen to actually *increment* — not merely to be present in the
/// packet. Some FTMS bridges pad the Expended Energy field with zeros, and taking
/// ownership on presence alone would save a zero-calorie workout.
///
/// The increment that triggers the handover is deliberately discarded: Apple's
/// estimate already covered that interval, so booking it too would double-count.
///
/// With `allowsPowerOwnership` (Calorie Source = Power, cycling only), the first
/// power reading above 0 W takes ownership instead, the machine's counter is
/// ignored, and `PowerEnergyAccumulator` books the energy. See
/// docs/specs/calorie-fix.md.
///
/// Machine handover only happens at all when `allowsMachineOwnership` is true, which tracks
/// the user's Calorie Source setting. It defaults to false because machine counters
/// are typically derived from mechanical work and read several times lower than a
/// heart-rate-informed estimate; letting one displace Apple's estimate mid-ride made
/// saved workouts report a fraction of the calories the Move ring had shown.
struct EnergyOwnership {
    /// What the caller should do with a machine total it just received.
    enum Outcome: Equatable {
        /// Nothing to record.
        case ignore
        /// Stop Apple's collection; the machine owns energy from here on.
        /// No kcal are booked for this packet.
        case takeOwnership
        /// Book this many kcal against HealthKit.
        case delta(kcal: Double)
    }

    private(set) var source: EnergySource = .appleEstimate
    private var lastMachineTotalKcal: Double?

    /// Whether the machine is permitted to take `activeEnergyBurned` from Apple.
    /// Driven by the Calorie Source setting; when false the machine's counter is
    /// never written to HealthKit and Apple's estimate owns the whole workout.
    var allowsMachineOwnership: Bool = false

    /// Whether reported power may take `activeEnergyBurned` from Apple.
    /// Driven by Calorie Source = Power (cycling workouts only).
    var allowsPowerOwnership: Bool = false

    init(allowsMachineOwnership: Bool = false, allowsPowerOwnership: Bool = false) {
        self.allowsMachineOwnership = allowsMachineOwnership
        self.allowsPowerOwnership = allowsPowerOwnership
    }

    /// Feed in an instantaneous power reading. Returns `.takeOwnership` once, on
    /// the first reading above 0 W while Apple still owns energy; `.ignore`
    /// otherwise. Booking the energy itself is `PowerEnergyAccumulator`'s job.
    mutating func applyPower(watts: Double) -> Outcome {
        guard allowsPowerOwnership, source == .appleEstimate, watts > 0 else { return .ignore }
        source = .powerEstimate
        return .takeOwnership
    }

    /// Feed in the machine's cumulative Expended Energy (kcal) from an FTMS packet.
    mutating func apply(machineTotalKcal total: Double) -> Outcome {
        // Apple keeps ownership outright; don't even track a baseline, so flipping the
        // setting mid-workout can't book a backlog as one burst.
        // Under Power, the machine's counter is never used.
        guard allowsMachineOwnership, !allowsPowerOwnership else { return .ignore }

        defer { lastMachineTotalKcal = total }

        guard let last = lastMachineTotalKcal else {
            // First total we've seen: establish a baseline, book nothing.
            return .ignore
        }

        switch source {
        case .appleEstimate:
            // Wait for proof the counter is live before displacing Apple's estimate.
            guard total > last else { return .ignore }
            source = .machineReported
            return .takeOwnership

        case .powerEstimate:
            // Power owns energy; the machine's counter is ignored.
            return .ignore

        case .machineReported:
            let delta = total - last
            // Guard against a device reset or a non-monotonic stream; the deferred
            // assignment re-baselines so we resume counting on the next packet.
            guard delta > 0 else { return .ignore }
            return .delta(kcal: delta)
        }
    }

    /// Drop the baseline so the next packet re-establishes it without booking a
    /// delta. Called on resume, so anything the machine counted during the pause
    /// isn't booked as a burst.
    mutating func rebaseline() {
        lastMachineTotalKcal = nil
    }

    /// Return to the start-of-workout state. `allowsMachineOwnership` and
    /// `allowsPowerOwnership` are configuration flags, not workout state, so they survive.
    mutating func reset() {
        source = .appleEstimate
        lastMachineTotalKcal = nil
    }
}
