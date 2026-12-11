//
//  WorkoutManager.swift
//  CaPowHr Watch App
//
//  Created by Luke Mulcahy on 9/15/25.
//

import Foundation
import HealthKit
import CoreBluetooth
#if DEBUG
import os
#endif

struct ScannedDevice: Identifiable, Hashable {
    let id: UUID
    let name: String
    let rssi: Int
    var iconName: String
}

enum HeartRateSource: String, CaseIterable {
    case auto = "auto"
    /// Prefer HR reported by the connected equipment (bike, treadmill, or rower).
    /// The raw value stays "bike" for backwards compatibility with stored settings.
    case bike = "bike"
    case watch = "watch"

    var displayName: String {
        switch self {
        case .auto: return "Auto (default)"
        case .bike: return "Equipment"
        case .watch: return "Apple Watch"
        }
    }
}

class WorkoutManager: NSObject, ObservableObject {
    // MARK: - Published Properties
    @Published var heartRate: Double = 0
    @Published var cyclingPower: Double = 0
    @Published var cyclingCadence: Double = 0
    @Published var cyclingSpeedMps: Double = 0
    @Published var workoutDuration: TimeInterval = 0
    @Published var isWorkoutActive: Bool = false
    @Published var isWorkoutPaused: Bool = false
    @Published var isAwaitingSave: Bool = false
    @Published var isShowingWorkoutSummary: Bool = false
    @Published var isConnectingDuringWorkout: Bool = false
    @Published var isEndingCollection: Bool = false
    @Published var isSavingWorkout: Bool = false
    @Published var workoutSummary: WorkoutSummaryData?
    @Published var connectedDevices: [String] = []
    @Published var distanceMeters: Double = 0
    @Published var activeEnergyKcal: Double = 0
    @Published var isDisplayOnlyMode: Bool = false
    @Published var lastErrorMessage: String? = nil
    @Published var showingErrorAlert: Bool = false
    @Published var alertTitle: String? = nil

    @Published var pendingDisplayOnlyStart: Bool = false
    
    // MARK: - Discovery
    @Published var scannedDevices: [ScannedDevice] = []
    @Published var isScanning: Bool = false
    
    // MARK: - Treadmill-specific Properties
    @Published var detectedDeviceType: FitnessDeviceType = .unknown
    @Published var treadmillSpeedMps: Double = 0
    @Published var treadmillInclinePercent: Double = 0
    
    // MARK: - Rower-specific Properties
    @Published var rowerStrokeRatePerMinute: Double = 0
    @Published var rowerStrokeCount: UInt16 = 0
    @Published var rowerPaceSeconds500m: Double = 0
    
    // MARK: - Current Workout Type
    @Published var currentWorkoutType: WorkoutType = .indoorCycle
    
    // MARK: - Health Services
    private let hkManager = HealthKitManager()
    private let statsTracker = WorkoutStatsTracker()
    
    // MARK: - CoreBluetooth
    private let bluetoothManager = BluetoothManager()
    
    // MARK: - Workout Timer
    private let workoutTimer = WorkoutTimer()

    
    // MARK: - HealthKit accumulation state
    private var lastEnergyUpdateTime: Date?
    private var lastDistanceUpdateTime: Date?
    private var lastDistanceMetersSaved: Double = 0
    private var hasSeenFTMSTotalDistance: Bool = false
    private var distanceEstimator = DistanceEstimator()
    private var cscDistanceEstimator = CSCDistanceEstimator()
    private var hasSeenCSCDistance: Bool = false
    private var lastSpeedForCSCCalibrationMps: Double?
    private var energyOwnership = EnergyOwnership()
    /// Power-based energy (Calorie Source = Power, cycling). See calorie-fix spec.
    private var powerEnergy = PowerEnergyAccumulator()
    /// Apple's collected total when power took ownership; the display continues from it.
    private var powerHandoverKcal: Double = 0
    #if DEBUG
    private var virtualBikeTimer: Timer?
    private var hasRunScriptedRide = false
    #endif
    /// Latest running total Apple's data source has collected into the builder.
    private var appleCollectedEnergyKcal: Double = 0
    private var prefersEquipmentHeartRate: Bool = false
    private var lastEquipmentHeartRateAt: Date?

    /// Metabolic kcal per joule of mechanical work. Cycling gross efficiency is ~24%,
    /// so 1 kJ at the pedals costs roughly 1 kcal (1 kJ / 0.24 = 4.18 kJ metabolic
    /// = 1.0 kcal). Dividing raw joules by 4184 would report mechanical work only,
    /// about 4x too low.
    private static let joulesPerMetabolicKcal: Double = 1004.0

    // MARK: - Stale metric timeout
    /// Instantaneous metrics freeze at their last value when a sensor stops
    /// notifying (e.g. the rider stops pedaling and crank events cease).
    /// Zero them when no update arrives within this window.
    private static let staleMetricTimeout: TimeInterval = 5
    private var lastPowerUpdateAt: Date?
    private var lastCadenceUpdateAt: Date?
    private var lastSpeedUpdateAt: Date?
    private var lastStrokeUpdateAt: Date?
    
    // MARK: - Heart Rate Source Preference
    private var heartRateSource: HeartRateSource {
        let rawValue = UserDefaults.standard.string(forKey: "heartRateSource") ?? HeartRateSource.auto.rawValue
        return HeartRateSource(rawValue: rawValue) ?? .auto
    }
    
    override init() {
        super.init()
        bluetoothManager.delegate = self
        attemptReconnectToTrustedDevices()
    }

    func attemptReconnectToTrustedDevices() {
        let trusted = TrustedDeviceStore.loadAll()
        guard !trusted.isEmpty else { return }
        bluetoothManager.reconnectTrustedDevices(trusted.map(\.id))
    }
    
    // MARK: - HealthKit Authorization
    func requestHealthKitAuthorization() { hkManager.requestAuthorization() }
    
    // MARK: - Workout Control
    func startWorkout(type: WorkoutType = .indoorCycle, connectIfNeeded: Bool = false) {
        guard !isWorkoutActive else { return }
        currentWorkoutType = type
        AppSettings.lastWorkoutType = type
        resetEnergyTracking()

        if connectIfNeeded && connectedDevices.isEmpty {
            isConnectingDuringWorkout = true
            startScanning()
            if let trusted = TrustedDeviceStore.mostRecent() {
                bluetoothManager.reconnect(to: trusted.id)
            }
        }

        let canShareWorkout = hkManager.isWorkoutSharingAuthorized()
        if !canShareWorkout {
            // Warn first; start display-only after user dismisses the alert
            DispatchQueue.main.async {
                self.alertTitle = "Limited Permissions"
                self.lastErrorMessage = "Workout will not be saved to Health because write permission is disabled. You can proceed to view live data, or enable workout write permissions for CaPowHr in the iPhone Health app."
                self.pendingDisplayOnlyStart = true
                self.showingErrorAlert = true
            }
            return
        }

        let configuration = hkManager.configuration(for: type)
        
        hkManager.beginWorkout(configuration: configuration) { [weak self] success, error in
            if let error = error {
                print("Error beginning workout collection: \(error.localizedDescription)")
                // Fallback to display-only mode after user dismisses alert
                DispatchQueue.main.async {
                    self?.alertTitle = "Limited Functionality"
                    self?.lastErrorMessage = "Unable to start a saveable workout (\(error.localizedDescription)). Live data will be shown, but the workout will not be saved."
                    self?.pendingDisplayOnlyStart = true
                    self?.showingErrorAlert = true
                }
            } else if success {
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.isWorkoutActive = true
                    self.isWorkoutPaused = false
                    self.hkManager.delegate = self
                    self.hkManager.startHeartRateQuery()
                    self.statsTracker.begin()
                    self.workoutTimer.onTick = { [weak self] seconds in
                        guard let self else { return }
                        self.workoutDuration = seconds
                        self.zeroStaleMetrics()
                    }
                    self.workoutTimer.start()
                    #if DEBUG
                    self.startVirtualBikeIfConfigured()
                    #endif

                    self.lastEnergyUpdateTime = Date()
                    // Note: Do NOT initialize lastDistanceUpdateTime here. If the bike
                    // provides totalDistanceMeters, the first call to btDidUpdateTotalDistance
                    // will establish the baseline. If we set it here, we risk double-counting
                    // distance when transitioning from speed-integration to total-distance mode.
                    self.lastDistanceMetersSaved = 0
                }
            } else {
                // Unknown failure: offer display-only after user dismisses alert
                DispatchQueue.main.async {
                    self?.alertTitle = "Limited Functionality"
                    self?.lastErrorMessage = "Unable to start a saveable workout. Live data will be shown, but the workout will not be saved."
                    self?.pendingDisplayOnlyStart = true
                    self?.showingErrorAlert = true
                }
            }
        }
    }

    private func resetDistanceTracking() {
        // Reset UI-facing distance and speed, and internal accumulation state
        distanceMeters = 0
        cyclingSpeedMps = 0
        lastDistanceUpdateTime = nil
        lastDistanceMetersSaved = 0
        hasSeenFTMSTotalDistance = false
        distanceEstimator.reset()
        cscDistanceEstimator.reset()
        hasSeenCSCDistance = false
        lastSpeedForCSCCalibrationMps = nil
    }

    private func resetEnergyTracking() {
        lastEnergyUpdateTime = nil
        // Read the Calorie Source setting once per workout, so changing it mid-ride
        // can't move ownership under a session that is already recording.
        let calorieSource = AppSettings.calorieSource
        energyOwnership.allowsMachineOwnership = (calorieSource == .equipment)
        // Power-based calories are calibrated for cycling only (AC17).
        energyOwnership.allowsPowerOwnership = (calorieSource == .power && currentWorkoutType == .indoorCycle)
        energyOwnership.reset()
        appleCollectedEnergyKcal = 0
        powerEnergy.reset()
        powerHandoverKcal = 0
    }

    private func resetHeartRateTracking() {
        prefersEquipmentHeartRate = false
        lastEquipmentHeartRateAt = nil
        DispatchQueue.main.async { self.heartRate = 0 }
    }

    func beginDisplayOnlyWorkoutIfPending() {
        guard pendingDisplayOnlyStart else { return }
        pendingDisplayOnlyStart = false
        resetEnergyTracking()
        isDisplayOnlyMode = true
        isWorkoutActive = true
        isWorkoutPaused = false
        hkManager.delegate = self
        hkManager.startHeartRateQuery()
        statsTracker.begin()
        workoutTimer.onTick = { [weak self] seconds in
            guard let self else { return }
            self.workoutDuration = seconds
            self.zeroStaleMetrics()
        }
        workoutTimer.start()
        #if DEBUG
        startVirtualBikeIfConfigured()
        #endif

        lastEnergyUpdateTime = Date()
        // Note: Do NOT initialize lastDistanceUpdateTime here. See comment in startWorkout().
        lastDistanceMetersSaved = 0
    }
    
    private var pendingSaveAfterEnd: Bool = false

    func pauseWorkout() {
        guard isWorkoutActive, !isWorkoutPaused else { return }
        isWorkoutPaused = true
        workoutTimer.pause()
        if !isDisplayOnlyMode {
            // AC14: book power energy up to the pause; nothing accrues while paused
            // (the rebaseline also keeps a Stop shortly after the pause from booking it).
            flushPowerEnergy(at: Date())
            powerEnergy.rebaseline()
            hkManager.pauseWorkout()
        }
    }

    func resumeWorkout() {
        guard isWorkoutActive, isWorkoutPaused else { return }
        isWorkoutPaused = false
        workoutTimer.resume()
        if !isDisplayOnlyMode {
            hkManager.resumeWorkout()
        }
        // Re-baseline the accumulators so anything the machine counted during the
        // pause (or a stale pre-pause timestamp) isn't booked as a burst on the
        // first post-resume packet.
        lastEnergyUpdateTime = Date()
        energyOwnership.rebaseline()
        powerEnergy.rebaseline()
        lastDistanceUpdateTime = nil
        distanceEstimator.reset()
        cscDistanceEstimator.rebaseline()
    }

    func recordLap() {
        guard isWorkoutActive else { return }
        _ = statsTracker.recordLap(
            totalDistanceMeters: distanceMeters,
            durationSeconds: workoutDuration
        )
    }

    func stopWorkout() {
        guard isWorkoutActive else { return }
        stopScanning()
        isConnectingDuringWorkout = false

        if isDisplayOnlyMode {
            finalizeStoppedWorkout(save: false)
            return
        }

        workoutTimer.stop(reset: false)
        hkManager.stopHeartRateQuery()
        isWorkoutActive = false
        isWorkoutPaused = false
        isEndingCollection = true

        let summary = statsTracker.makeSummary(
            workoutType: currentWorkoutType,
            durationSeconds: workoutDuration,
            distanceMeters: distanceMeters,
            isDisplayOnlyMode: false
        )
        workoutSummary = summary
        #if DEBUG
        stopVirtualBike()
        #endif

        // AC15: write the last power-energy interval before ending collection, so
        // the saved workout includes it.
        if let interval = takeFinalPowerEnergy(at: Date()) {
            logPowerEnergy(interval, note: "final")
            hkManager.addEnergyBurnedSample(interval.kcal, start: interval.start, end: interval.end) { [weak self] in
                self?.endCollectionAfterStop()
            }
        } else {
            endCollectionAfterStop()
        }
    }

    private func endCollectionAfterStop() {
        hkManager.endWorkoutCollection { success, error in
            if let error = error {
                print("Error ending workout collection: \(error.localizedDescription)")
            }
            DispatchQueue.main.async {
                self.isEndingCollection = false
                if self.pendingSaveAfterEnd {
                    self.pendingSaveAfterEnd = false
                    self.finishWorkout()
                } else if AppSettings.workoutSaveMode == .autoSave {
                    self.isAwaitingSave = true
                    self.confirmSaveWorkout()
                } else {
                    self.isShowingWorkoutSummary = true
                }
            }
        }
    }

    func proceedFromSummaryToSaveDiscard() {
        isShowingWorkoutSummary = false
        isAwaitingSave = true
    }

    private func finalizeStoppedWorkout(save: Bool) {
        DispatchQueue.main.async {
            #if DEBUG
            self.stopVirtualBike()
            #endif
            self.isWorkoutActive = false
            self.isWorkoutPaused = false
            self.isAwaitingSave = false
            self.isShowingWorkoutSummary = false
            self.workoutTimer.stop()
            self.hkManager.stopHeartRateQuery()
            if !save {
                self.resetWorkoutMetrics()
            }
            self.isDisplayOnlyMode = false
        }
    }

    private func resetWorkoutMetrics() {
        heartRate = 0
        cyclingPower = 0
        cyclingCadence = 0
        workoutDuration = 0
        activeEnergyKcal = 0
        resetDistanceTracking()
        resetEnergyTracking()
        resetHeartRateTracking()
        treadmillSpeedMps = 0
        treadmillInclinePercent = 0
        rowerStrokeRatePerMinute = 0
        rowerStrokeCount = 0
        rowerPaceSeconds500m = 0
        detectedDeviceType = .unknown
        workoutSummary = nil
        statsTracker.reset()
        lastPowerUpdateAt = nil
        lastCadenceUpdateAt = nil
        lastSpeedUpdateAt = nil
        lastStrokeUpdateAt = nil
    }

    /// Called from the 1 Hz workout tick: zero instantaneous metrics whose
    /// sensor stream has gone quiet so the display doesn't freeze at the
    /// last-received value after the rider stops.
    private func zeroStaleMetrics(now: Date = Date()) {
        func isStale(_ date: Date?) -> Bool {
            guard let date else { return false }
            return now.timeIntervalSince(date) > Self.staleMetricTimeout
        }
        if isStale(lastPowerUpdateAt) {
            cyclingPower = 0
            lastPowerUpdateAt = nil
        }
        if isStale(lastCadenceUpdateAt) {
            cyclingCadence = 0
            lastCadenceUpdateAt = nil
        }
        if isStale(lastSpeedUpdateAt) {
            cyclingSpeedMps = 0
            treadmillSpeedMps = 0
            lastSpeedUpdateAt = nil
        }
        if isStale(lastStrokeUpdateAt) {
            rowerStrokeRatePerMinute = 0
            rowerPaceSeconds500m = 0
            lastStrokeUpdateAt = nil
        }
    }
    
    private func finishWorkout() {
        hkManager.finishWorkout { [weak self] success, _ in
            if success { print("Workout saved successfully") }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isAwaitingSave = false
                self.isShowingWorkoutSummary = false
                self.isSavingWorkout = false
                self.workoutTimer.stop()
                self.hkManager.stopHeartRateQuery()
                self.disconnectAllPeripherals()
                self.resetWorkoutMetrics()
            }
        }
    }

    // MARK: - Post-workout actions
    func confirmSaveWorkout() {
        isSavingWorkout = true
        if isEndingCollection {
            pendingSaveAfterEnd = true
            return
        }
        finishWorkout()
    }
    
    func discardCurrentWorkout() {
        hkManager.discardWorkout()
        print("Workout discarded")
        finalizeStoppedWorkout(save: false)
    }
    
    // Heart rate query handled by HealthKitManager
    
    // Workout timing handled by WorkoutTimer
    
    // MARK: - Bluetooth Scanning
    // isScanning is driven by btDidChangeScanningState so the UI tracks the real
    // radio state, including deferred starts (Bluetooth still powering on) and
    // the automatic restarts after a disconnect or failed connect.
    func startScanning() {
        scannedDevices.removeAll() // Clear old results
        bluetoothManager.startScanning()
    }

    func stopScanning() {
        bluetoothManager.stopScanning()
    }

    func connect(to device: ScannedDevice) {
        bluetoothManager.connect(to: device.id) // Manager stops scanning itself
    }
    
    func disconnectSensors() {
        stopScanning()
        bluetoothManager.disconnectAll()
    }
    
    private func disconnectAllPeripherals() {
        // Delegated to BluetoothManager
        bluetoothManager.disconnectAll()
        connectedDevices.removeAll()
    }
    
    // Sample writes are delegated to HealthKitManager
    
    /// Routes distance samples to the correct HealthKit type based on the current workout.
    private func addDistanceSampleForCurrentWorkout(_ meters: Double, start: Date, end: Date) {
        switch currentWorkoutType {
        case .indoorRun, .indoorWalk:
            hkManager.addWalkingRunningDistanceSample(meters, start: start, end: end)
        case .indoorCycle, .indoorRow:
            hkManager.addDistanceSample(meters, start: start, end: end)
        }
    }

    // MARK: - Shared equipment data handlers

    /// Applies an FTMS heart-rate field (bike, treadmill, or rower) according to the user's
    /// heart-rate source preference. `nil` means the packet omitted the HR field entirely,
    /// which is distinct from an explicit zero reading.
    private func handleEquipmentHeartRate(_ heartRateBpm: UInt8?) {
        let source = heartRateSource

        guard let hr = heartRateBpm else {
            // HR field missing from this packet.
            switch source {
            case .bike:
                prefersEquipmentHeartRate = true
                DispatchQueue.main.async { self.heartRate = 0 }
            case .watch:
                prefersEquipmentHeartRate = false
            case .auto:
                // If equipment HR disappears for a while, allow watch HR to take over again.
                if prefersEquipmentHeartRate, let last = lastEquipmentHeartRateAt,
                   Date().timeIntervalSince(last) > 10 {
                    prefersEquipmentHeartRate = false
                }
            }
            return
        }

        if hr > 0 {
            let bpm = Double(hr)
            lastEquipmentHeartRateAt = Date()
            switch source {
            case .bike, .auto:
                prefersEquipmentHeartRate = true
                DispatchQueue.main.async {
                    self.heartRate = bpm
                    // HR samples keep flowing to HealthKit during a pause (the chart
                    // should stay continuous) but shouldn't skew the workout average.
                    if !self.isWorkoutPaused { self.statsTracker.recordHeartRate(bpm) }
                }
                hkManager.addHeartRateSample(bpm)
            case .watch:
                prefersEquipmentHeartRate = false
            }
        } else {
            // Explicit zero: never let it "win" against the watch in auto mode.
            switch source {
            case .bike:
                prefersEquipmentHeartRate = true
                lastEquipmentHeartRateAt = nil
                DispatchQueue.main.async { self.heartRate = 0 }
            case .watch:
                prefersEquipmentHeartRate = false
            case .auto:
                prefersEquipmentHeartRate = false
                lastEquipmentHeartRateAt = nil
            }
        }
    }

    /// Applies an FTMS Expended Energy total (kcal) from any machine type.
    ///
    /// Apple's estimate owns `activeEnergyBurned` until this counter is seen to actually
    /// increment; from that point the machine owns it and we write the deltas ourselves.
    /// See `EnergyOwnership` for why presence of the field alone isn't enough.
    private func handleEquipmentEnergy(totalKcal: UInt16?) {
        guard let total = totalKcal else { return }

        // While paused, don't accrue energy; resumeWorkout() re-baselines so the first
        // post-resume packet doesn't book the pause as a burst.
        guard !isWorkoutPaused else { return }

        let now = Date()
        switch energyOwnership.apply(machineTotalKcal: Double(total)) {
        case .ignore:
            break

        case .takeOwnership:
            hkManager.stopCollectingActiveEnergy()
            // Continue the displayed total from what Apple already collected, so the
            // number stays monotonic and matches what the saved workout will hold.
            let collected = appleCollectedEnergyKcal
            DispatchQueue.main.async { self.activeEnergyKcal = collected }

        case .delta(let kcal):
            if let lastTime = lastEnergyUpdateTime {
                hkManager.addEnergyBurnedSample(kcal, start: lastTime, end: now)
                // Accumulate deltas rather than mirroring the machine's session total,
                // so the displayed calories match what we record.
                DispatchQueue.main.async { self.activeEnergyKcal += kcal }
            }
        }

        lastEnergyUpdateTime = now
    }
}

// MARK: - Power-based energy (calorie-fix spec)
extension WorkoutManager {
    /// Hands `activeEnergyBurned` to power on the first reading above 0 W (when
    /// Calorie Source = Power), then books power energy in intervals (AC12–AC13).
    fileprivate func handlePowerEnergy(watts: Double, at now: Date) {
        if energyOwnership.applyPower(watts: watts) == .takeOwnership {
            hkManager.stopCollectingActiveEnergy()
            // Keep whatever Apple already collected; continue the display from it.
            powerHandoverKcal = appleCollectedEnergyKcal
            #if DEBUG
            EnergyDebugLog.logger.notice("power took ownership: appleCollectedKcal=\(self.powerHandoverKcal, privacy: .public)")
            #endif
        }
        guard energyOwnership.source == .powerEstimate else { return }

        if let interval = powerEnergy.record(watts: watts, at: now) {
            writePowerEnergy(interval)
        }
        let shown = powerHandoverKcal + powerEnergy.totalKcal
        DispatchQueue.main.async { self.activeEnergyKcal = shown }
    }

    /// Writes pending power energy up to `time` (AC14).
    fileprivate func flushPowerEnergy(at time: Date) {
        guard let interval = takeFinalPowerEnergy(at: time) else { return }
        writePowerEnergy(interval)
    }

    /// The pending power-energy interval up to `time`, if power owns energy.
    fileprivate func takeFinalPowerEnergy(at time: Date) -> EnergyInterval? {
        guard !isDisplayOnlyMode, energyOwnership.source == .powerEstimate else { return nil }
        return powerEnergy.flush(at: time)
    }

    private func writePowerEnergy(_ interval: EnergyInterval) {
        logPowerEnergy(interval, note: "write")
        hkManager.addEnergyBurnedSample(interval.kcal, start: interval.start, end: interval.end)
    }

    fileprivate func logPowerEnergy(_ interval: EnergyInterval, note: String) {
        #if DEBUG
        let seconds = interval.end.timeIntervalSince(interval.start)
        EnergyDebugLog.logger.notice("power energy \(note, privacy: .public): kcal=\(interval.kcal, privacy: .public) seconds=\(seconds, privacy: .public) totalKcal=\(self.powerEnergy.totalKcal, privacy: .public)")
        #endif
    }

    #if DEBUG
    /// Debug-only fake bike for the simulator (AC19). Feeds the configured power,
    /// cadence and speed once per second through the same entry points real
    /// Bluetooth uses, until the workout stops.
    fileprivate func startVirtualBikeIfConfigured() {
        let config = VirtualBikeConfig()
        guard config.isEnabled, currentWorkoutType == .indoorCycle else { return }
        EnergyDebugLog.logger.notice("virtual bike on: watts=\(config.watts, privacy: .public) cadence=\(config.cadenceRpm, privacy: .public) speedMps=\(config.speedMps, privacy: .public)")
        virtualBikeTimer?.invalidate()
        virtualBikeTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.isWorkoutActive else { return }
            self.btDidUpdatePower(watts: config.watts)
            self.btDidUpdateCadence(rpm: config.cadenceRpm)
            self.btDidUpdateSpeed(mps: config.speedMps)
        }
    }

    fileprivate func stopVirtualBike() {
        virtualBikeTimer?.invalidate()
        virtualBikeTimer = nil
    }

    /// Debug-only scripted ride (AC23): start an Indoor Cycle, optionally pause and
    /// resume once, then stop and save, through the same methods the buttons call.
    /// Runs at most once per app launch.
    func runScriptedRideIfConfigured() {
        let script = ScriptedRideConfig()
        guard script.isEnabled, !hasRunScriptedRide else { return }
        hasRunScriptedRide = true
        EnergyDebugLog.logger.notice("scripted ride: ride=\(script.rideSeconds, privacy: .public)s pauseAt=\(script.pauseAtSeconds, privacy: .public)s pause=\(script.pauseSeconds, privacy: .public)s stopAt=\(script.stopAtSeconds, privacy: .public)s")

        let main = DispatchQueue.main
        main.asyncAfter(deadline: .now() + script.startDelaySeconds) { [weak self] in
            guard let self, !self.isWorkoutActive else { return }
            EnergyDebugLog.logger.notice("scripted ride: start")
            self.startWorkout(type: .indoorCycle)

            if script.hasPause {
                main.asyncAfter(deadline: .now() + script.pauseAtSeconds) { [weak self] in
                    EnergyDebugLog.logger.notice("scripted ride: pause")
                    self?.pauseWorkout()
                }
                main.asyncAfter(deadline: .now() + script.pauseAtSeconds + script.pauseSeconds) { [weak self] in
                    EnergyDebugLog.logger.notice("scripted ride: resume")
                    self?.resumeWorkout()
                }
            }
            main.asyncAfter(deadline: .now() + script.stopAtSeconds) { [weak self] in
                guard let self, self.isWorkoutActive else {
                    EnergyDebugLog.logger.notice("scripted ride: no active workout at stop time")
                    return
                }
                // Display-only workouts have nothing to save (no Health permission).
                let canSave = !self.isDisplayOnlyMode
                EnergyDebugLog.logger.notice("scripted ride: stop, save=\(canSave, privacy: .public)")
                self.stopWorkout()
                if canSave { self.confirmSaveWorkout() }
            }
        }
    }
    #endif
}

// MARK: - BluetoothManagerDelegate
extension WorkoutManager: BluetoothManagerDelegate {
    /// EMA factor for displayed RSSI. New samples get this weight; previous smoothed value gets (1 - alpha).
    /// Picked to track real signal-strength changes within ~1s while damping advert-to-advert jitter
    /// so rows in the picker don't swap on every packet.
    private static let rssiSmoothingAlpha: Double = 0.3

    func btDidDiscoverDevice(name: String, identifier: UUID, rssi: Int, advertisementData: [String: Any]) {
        let derivedIcon = Self.iconForAdvertisement(advertisementData)

        DispatchQueue.main.async {
            if let idx = self.scannedDevices.firstIndex(where: { $0.id == identifier }) {
                let prev = self.scannedDevices[idx]

                // Smooth RSSI so the displayed signal tracks reality but row order is stable.
                let alpha = Self.rssiSmoothingAlpha
                let smoothedRSSI = Int((Double(prev.rssi) * (1.0 - alpha) + Double(rssi) * alpha).rounded())

                // Don't downgrade a more-specific icon (e.g., "figure.run") to a generic one
                // ("sensor.fill" / "figure.mixed.cardio") just because this particular advert
                // packet happened to omit FTMS service data. BLE devices commonly rotate
                // between adv packets and scan responses, and only one of them carries the
                // full FTMS service data.
                let nextIcon = Self.iconSpecificity(derivedIcon) >= Self.iconSpecificity(prev.iconName)
                    ? derivedIcon
                    : prev.iconName

                self.scannedDevices[idx] = ScannedDevice(
                    id: identifier,
                    name: name,
                    rssi: smoothedRSSI,
                    iconName: nextIcon
                )
            } else {
                self.scannedDevices.append(
                    ScannedDevice(id: identifier, name: name, rssi: rssi, iconName: derivedIcon)
                )
            }

            // Strongest signal first (RSSI is negative; less negative = stronger).
            // Tie-break on UUID so rows with identical smoothed RSSI don't swap on every update.
            self.scannedDevices.sort { lhs, rhs in
                if lhs.rssi != rhs.rssi { return lhs.rssi > rhs.rssi }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
    }

    /// Higher = more confident classification. Used to avoid replacing a specific icon with
    /// a generic one when a later advert packet doesn't include FTMS service data.
    private static func iconSpecificity(_ icon: String) -> Int {
        switch icon {
        case "sensor.fill": return 0          // unknown
        case "figure.mixed.cardio": return 1  // generic FTMS
        default: return 2                     // specific machine type
        }
    }

    /// Derive a SF Symbol name from an advertisement packet. Returns the most specific icon
    /// the packet supports; callers should prefer the highest-specificity icon seen so far.
    private static func iconForAdvertisement(_ advertisementData: [String: Any]) -> String {
        var icon = "sensor.fill" // Default

        // 1. Check Service UUIDs for basic classification.
        if let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] {
            if services.contains(BluetoothUUIDs.Service.cyclingSpeedCadence) ||
               services.contains(BluetoothUUIDs.Service.cyclingPower) {
                icon = "bicycle"
            } else if services.contains(BluetoothUUIDs.Service.fitnessMachine) {
                // FTMS - fallback before service-data parse below may refine it.
                icon = "figure.mixed.cardio"
            }
        }

        // 2. Parse FTMS Service Data for machine type (preferred method).
        // FTMS v1.0 advertisement data format: Byte 0 = Flags, Bytes 1-2 = Fitness Machine Type
        // (little-endian bitfield).
        // Bit definitions for Fitness Machine Type:
        //   Bit 0: Treadmill Supported
        //   Bit 1: Cross Trainer Supported
        //   Bit 2: Step Climber Supported
        //   Bit 3: Stair Climber Supported
        //   Bit 4: Rower Supported
        //   Bit 5: Indoor Bike Supported
        if let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data],
           let ftmsData = serviceData[BluetoothUUIDs.Service.fitnessMachine],
           ftmsData.count >= 3 {
            let machineType = UInt16(ftmsData[1]) | (UInt16(ftmsData[2]) << 8)

            // Check bits in priority order (most specific first).
            if (machineType & 0x0001) != 0 {
                icon = "figure.run"           // Treadmill
            } else if (machineType & 0x0010) != 0 {
                icon = "oar.2.crossed"        // Rower
            } else if (machineType & 0x0020) != 0 {
                icon = "bicycle"              // Indoor Bike
            } else if (machineType & 0x0002) != 0 {
                icon = "figure.elliptical"    // Cross Trainer
            } else if (machineType & 0x000C) != 0 {
                icon = "figure.stairs"        // Step / Stair Climber
            }
        }

        return icon
    }
    
    func btDidConnect(to name: String) {
        DispatchQueue.main.async {
            if !self.connectedDevices.contains(name) { self.connectedDevices.append(name) }
            self.isConnectingDuringWorkout = false
        }
    }

    func btDidConnectDevice(id: UUID, name: String, deviceType: FitnessDeviceType) {
        DispatchQueue.main.async {
            TrustedDeviceStore.remember(id: id, name: name, deviceType: deviceType)
            if self.detectedDeviceType == .unknown, deviceType != .unknown {
                self.detectedDeviceType = deviceType
            }
        }
    }
    
    func btDidFailToConnect(name: String, error: Error?) {
        print("Failed to connect to: \(name) error: \(error?.localizedDescription ?? "unknown")")
    }
    
    func btDidDisconnect(name: String, error: Error?) {
        DispatchQueue.main.async {
            self.connectedDevices.removeAll { $0 == name }
        }
    }
    
    func btDidUpdatePower(watts: Double) {
        lastPowerUpdateAt = Date()
        DispatchQueue.main.async {
            self.cyclingPower = watts
            if !self.isWorkoutPaused { self.statsTracker.recordPower(watts) }
        }
        // While paused, keep showing live values but don't record samples or
        // accrue energy; resumeWorkout() re-baselines the accumulators.
        guard !isWorkoutPaused else { return }
        hkManager.addPowerSample(watts)
        if !isDisplayOnlyMode {
            handlePowerEnergy(watts: watts, at: Date())
        }

        // Display-only mode has no HKWorkoutBuilder, so Apple's data source never runs and
        // nothing else would populate the calories card. Estimate it from mechanical power.
        // Never written to HealthKit — in a real workout Apple owns activeEnergyBurned
        // unless the machine has taken over, and either way this would double-count.
        guard isDisplayOnlyMode, energyOwnership.source == .appleEstimate else { return }
        let now = Date()
        if let last = lastEnergyUpdateTime {
            let dt = now.timeIntervalSince(last)
            if dt > 0 {
                let kcal = (watts * dt) / Self.joulesPerMetabolicKcal
                if kcal > 0 {
                    DispatchQueue.main.async { self.activeEnergyKcal += kcal }
                }
            }
        }
        lastEnergyUpdateTime = now
    }

    func btDidUpdateCadence(rpm: Double) {
        lastCadenceUpdateAt = Date()
        DispatchQueue.main.async {
            self.cyclingCadence = rpm
            if !self.isWorkoutPaused { self.statsTracker.recordCadence(rpm) }
        }
        guard !isWorkoutPaused else { return }
        hkManager.addCadenceSample(rpm)
    }

    func btDidUpdateSpeed(mps: Double) {
        lastSpeedUpdateAt = Date()
        DispatchQueue.main.async { self.cyclingSpeedMps = mps }

        // Cache latest speed for CSC circumference calibration.
        lastSpeedForCSCCalibrationMps = mps

        // While paused, show live speed but don't write samples or integrate distance.
        guard !isWorkoutPaused else { return }

        if currentWorkoutType == .indoorRun {
            hkManager.addSpeedSample(mps, isRunning: true)
        } else if currentWorkoutType == .indoorWalk {
            hkManager.addSpeedSample(mps, isRunning: false)
        }

        // If the bike provides cumulative distance, prefer that.
        guard !hasSeenFTMSTotalDistance else { return }

        // If CSC wheel distance is active, prefer CSC-based distance rather than integrating speed.
        guard !hasSeenCSCDistance else { return }

        let now = Date()
        guard let sample = distanceEstimator.update(speedMps: mps, now: now) else { return }

        // Update the UI-facing cumulative distance and write HealthKit delta samples.
        DispatchQueue.main.async { self.distanceMeters += sample.deltaMeters }
        addDistanceSampleForCurrentWorkout(sample.deltaMeters, start: sample.start, end: sample.end)
    }

    func btDidUpdateTotalDistance(meters: Double) {
        hasSeenFTMSTotalDistance = true
        distanceEstimator.reset()
        cscDistanceEstimator.reset()

        // While paused, ignore machine totals entirely; resumeWorkout() clears
        // lastDistanceUpdateTime so the next packet re-baselines against the
        // machine's cumulative counter and pause movement is excluded.
        guard !isWorkoutPaused else { return }

        let now = Date()
        if let lastTime = lastDistanceUpdateTime {
            let delta = meters - lastDistanceMetersSaved
            if delta > 0 {
                addDistanceSampleForCurrentWorkout(delta, start: lastTime, end: now)
                let dt = now.timeIntervalSince(lastTime)
                if dt > 0 {
                    lastSpeedUpdateAt = now
                    DispatchQueue.main.async { self.cyclingSpeedMps = delta / dt }
                }
                // Accumulate deltas rather than mirroring the machine's session
                // total, so the displayed distance matches what we record.
                DispatchQueue.main.async { self.distanceMeters += delta }
            }
        }
        // Always advance the baselines: stalled frames (delta == 0) shouldn't
        // stretch the next sample's time window and skew the derived speed, and
        // a device counter reset (delta < 0) should re-baseline immediately
        // instead of blocking all future samples until the counter catches up.
        lastDistanceMetersSaved = meters
        lastDistanceUpdateTime = now
    }
    
    func btDidUpdateConnectedDevices(_ names: [String]) {
        DispatchQueue.main.async { self.connectedDevices = names }
    }

    func btDidUpdateIndoorBike(_ bikeData: IndoorBikeData) {
        handleEquipmentHeartRate(bikeData.heartRateBpm)
        handleEquipmentEnergy(totalKcal: bikeData.totalEnergyKcal)
    }

    func btDidUpdateCSC(wheelRev: UInt32?, wheelTime: UInt16?, crankRev: UInt16?, crankTime: UInt16?) {
        // Distance estimation from CSC wheel data (if present). Many bikes send crank-only; in that case we do nothing.
        guard !hasSeenFTMSTotalDistance else { return }
        guard let rev = wheelRev, let time = wheelTime else { return }

        // While paused, don't accrue wheel distance; resumeWorkout() re-baselines
        // the estimator so pause revolutions aren't counted.
        guard !isWorkoutPaused else { return }

        // Mark CSC distance as our preferred non-FTMS-distance source and disable speed integration.
        hasSeenCSCDistance = true
        distanceEstimator.reset()

        let delta = cscDistanceEstimator.update(
            wheelRev: rev,
            wheelTime: time,
            speedMpsForCalibration: lastSpeedForCSCCalibrationMps
        )
        guard let deltaMeters = delta, deltaMeters > 0 else { return }

        DispatchQueue.main.async { self.distanceMeters += deltaMeters }

        // We don't have absolute timestamps from CSC ticks, so use wall clock for HealthKit sample bounds.
        // The delta is still correct; the time window just reflects arrival cadence.
        let end = Date()
        let start = end.addingTimeInterval(-1)
        addDistanceSampleForCurrentWorkout(deltaMeters, start: start, end: end)
    }

    func btDidUpdateTreadmill(_ treadmill: TreadmillData) {
        // Update treadmill-specific metrics
        if let speedMps = treadmill.instantaneousSpeedMps {
            lastSpeedUpdateAt = Date()
            DispatchQueue.main.async { self.treadmillSpeedMps = speedMps }
            if currentWorkoutType == .indoorRun {
                hkManager.addSpeedSample(speedMps, isRunning: true)
            } else if currentWorkoutType == .indoorWalk {
                hkManager.addSpeedSample(speedMps, isRunning: false)
            }
        }
        if let incline = treadmill.inclinePercent {
            DispatchQueue.main.async { self.treadmillInclinePercent = incline }
        }

        handleEquipmentHeartRate(treadmill.heartRateBpm)
        handleEquipmentEnergy(totalKcal: treadmill.totalEnergyKcal)
    }

    func btDidUpdateRower(_ rower: RowerData) {
        // Update rower-specific metrics
        if let strokeRate = rower.strokeRatePerMinute {
            lastStrokeUpdateAt = Date()
            DispatchQueue.main.async { self.rowerStrokeRatePerMinute = strokeRate }
        }
        if let strokeCount = rower.strokeCount {
            DispatchQueue.main.async { self.rowerStrokeCount = strokeCount }
        }
        if let pace = rower.instantaneousPaceSeconds500m {
            lastStrokeUpdateAt = Date()
            DispatchQueue.main.async { self.rowerPaceSeconds500m = pace }
        }

        handleEquipmentHeartRate(rower.heartRateBpm)
        handleEquipmentEnergy(totalKcal: rower.totalEnergyKcal)
    }

    func btDidDetectDeviceType(_ type: FitnessDeviceType) {
        DispatchQueue.main.async {
            self.detectedDeviceType = type
        }
    }

    func btDidChangeScanningState(_ isScanning: Bool) {
        DispatchQueue.main.async {
            self.isScanning = isScanning
        }
    }
}

// MARK: - HealthKitManagerDelegate
extension WorkoutManager: HealthKitManagerDelegate {
    func hkDidUpdateHeartRate(_ bpm: Double) {
        let source = heartRateSource
        
        switch source {
        case .bike:
            // In bike mode, always ignore watch HR - only use bike HR or show zero
            return
        case .watch:
            // In watch mode, always use watch HR
            DispatchQueue.main.async {
                self.heartRate = bpm
                if !self.isWorkoutPaused { self.statsTracker.recordHeartRate(bpm) }
            }
            hkManager.addHeartRateSample(bpm)
        case .auto:
            // Auto mode: only use watch HR if we are not actively receiving equipment HR
            if prefersEquipmentHeartRate { return }
            DispatchQueue.main.async {
                self.heartRate = bpm
                if !self.isWorkoutPaused { self.statsTracker.recordHeartRate(bpm) }
            }
            hkManager.addHeartRateSample(bpm)
        }
    }

    func hkDidUpdateActiveEnergy(_ kcal: Double) {
        // Track Apple's total even after the machine takes over, so the handover has a
        // value to continue the display from.
        appleCollectedEnergyKcal = kcal
        guard energyOwnership.source == .appleEstimate else { return }
        activeEnergyKcal = kcal
    }

    func hkWorkoutSessionDidFail(_ message: String) {
        // The error alert lives on StartView, so a failure raised mid-workout surfaces
        // when the rider returns to the start screen. Word it to read correctly then.
        alertTitle = "Workout Interrupted"
        lastErrorMessage = "The workout session stopped unexpectedly (\(message)). Recording may have ended early."
        showingErrorAlert = true
    }
}

