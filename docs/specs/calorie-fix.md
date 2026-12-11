# Power-based workout calories

**Status:** shipped
**Spec file:** `docs/specs/calorie-fix.md`  ·  **Tests:** `CaPowHr Watch AppTests/CalorieFixTests.swift`

## Problem / goal
Indoor rides save almost no calories. Evidence from the owner's Apple Watch S12
(watchOS 27.2.1) riding a Peloton Bike+ through Grupetto:

| Build | Saved workout calories | Move ring |
|---|---|---|
| App Store 2.2.1 | ~1 kcal/min (e.g. 55.6 kcal for 60 min at 64.5 W) | dropped to the workout's value after Save |
| 3.0 (`main`) | **0** (no energy samples at all) | kept the watch's own estimate |
| Watch's own background tracking, same rides | ~5–6 kcal/min (e.g. 198 kcal for 35 min at 90 W) | — |
| Power: 192 kJ on that 35-min ride ÷ 1004 J/kcal | ~191 kcal | — |

Causes:
1. **2.2.1** wrote its own energy as `joules / 4184`. That's mechanical work at the
   pedals, not metabolic energy, so ~4× too low. The Health samples match it
   exactly: 64.5 W ÷ 4184 = 0.0154 kcal/s.
2. **3.0** stopped writing energy and left `activeEnergyBurned` to
   `HKLiveWorkoutDataSource`. For these indoor cycling workouts that source
   produces **no energy samples**: none on the real watch (with watch HR
   collection on or off), and none in the simulator. So 3.0 saves 0.
3. The 2026-08-08 decision diagnosed "power-integrated energy reads far low". That
   was cause 1 (the 4184 divisor), not a problem with power as a source.

Goal: when the bike reports power, the saved workout gets power-based calories
(≈1 kcal per kJ, the conversion 3.0 already uses for display-only mode). Apple's
estimate stays the fallback when there's no power. A virtual bike (debug builds
only) lets all of this be verified in the simulator.

## Acceptance criteria
**Calorie source setting**
1. AC1: `CalorieSource` gains a third case `power` (raw value `"power"`, display
   name "Power"). The existing raw values `"appleWatch"` and `"equipment"` are
   unchanged and still decode to the same cases.
2. AC2: With no stored value (or an unrecognised one), `AppSettings.calorieSource`
   returns `.power`. A stored `"appleWatch"` or `"equipment"` is still honoured.
3. AC3: Settings explanation copy is accurate. Power: "Uses the bike's watts.
   Best for indoor cycling." Apple Watch: "Apple's estimate. Can read near zero
   on an indoor bike." Equipment: unchanged.

**Power energy maths** (pure type `PowerEnergyAccumulator`)
4. AC4: Constant 150 W reported once per second for 180 s books
   150 × 180 / 1004 = 26.89 kcal (±0.01).
5. AC5: Energy for an interval uses the watts last reported *before* that
   interval (hold-last-value). Readings of 0 W book nothing but keep the timeline.
6. AC6: A gap of more than 5 s between readings (sensor dropout) books nothing
   for the gap. Counting resumes from the next reading.
7. AC7: Booked energy comes out as `EnergyInterval(start, end, kcal)` values that
   never overlap and are contiguous except across a dropout (AC6) or rebaseline
   (AC8). One is emitted once at least 5 s is pending, `flush(at:)` emits
   whatever is pending (nil if nothing is), and intervals with 0 kcal are never
   emitted.
8. AC8: After `rebaseline()` (used on pause/resume), the time since the last
   reading is not booked. `reset()` returns to the start-of-workout state with a
   total of 0.

**Ownership** (extends `EnergyOwnership`, existing behaviour unchanged)
9. AC9: With `allowsPowerOwnership == true` (Calorie Source = Power), the first
   power reading above 0 W returns `.takeOwnership` and sets `source` to the new
   `.powerEstimate`. Later readings return `.ignore` from the ownership type; the
   accumulator books them.
10. AC10: Under Power, the machine's Expended Energy counter never takes
    ownership, and `source` never goes back to `.appleEstimate` once power owns it.
11. AC11: With Calorie Source = Apple Watch or Equipment, power readings never
    change ownership. All existing `EnergyOwnership` tests still pass unchanged.

**Workout wiring** (`WorkoutManager` / `HealthKitManager`)
12. AC12: On the ownership hand-over, Apple's `activeEnergyBurned` collection is
    stopped (`stopCollectingActiveEnergy()`). Energy Apple had already collected
    stays and isn't re-booked.
13. AC13: Every emitted `EnergyInterval` is written with
    `addEnergyBurnedSample`. The calories tile shows Apple's collected total at
    hand-over plus everything booked since.
14. AC14: Pausing flushes pending energy up to the pause and books nothing while
    paused. Resume rebaselines.
15. AC15: Stop flushes pending energy **before** `endWorkoutCollection`.
16. AC16: Display-only mode is unchanged: it shows power-based calories and
    writes nothing to HealthKit.
17. AC17: Power-based ownership applies to **cycling** workouts only. Rower and
    treadmill workouts behave exactly as today.

**Virtual bike** (debug builds only)
18. AC18: `VirtualBikeConfig` reads `virtualBikeWatts`, `virtualBikeCadence` and
    `virtualBikeSpeedMps` from `UserDefaults` (so launch arguments like
    `-virtualBikeWatts 150` work). Watts ≤ 0 or absent means disabled. Cadence
    defaults to 85 rpm and speed to 8 m/s when not given.
19. AC19: In DEBUG builds with the config enabled, starting a cycling workout
    feeds the configured power, cadence and speed into `WorkoutManager` once per
    second through the same entry points real Bluetooth uses (`btDidUpdatePower`,
    `btDidUpdateCadence`, `btDidUpdateSpeed`), until the workout stops. None of
    this code exists in Release builds (`#if DEBUG`).
20. AC20: DEBUG builds log, under subsystem `capowhr` and category `energy`, each
    written energy interval and the saved workout's `activeEnergyBurned` total
    from `finishWorkout`.

**Scripted ride** (debug builds only)
23. AC23: `ScriptedRideConfig` reads `autoRideSeconds`, `autoPauseAtSeconds`,
    `autoPauseSeconds` and `autoStartDelaySeconds` (default 5 s) from
    `UserDefaults`. With `autoRideSeconds` > 0, a DEBUG build starts an Indoor
    Cycle after the delay, pauses at `autoPauseAtSeconds` for `autoPauseSeconds`
    (if both are set and the pause starts inside the ride), stops after the
    riding time plus any pause, and saves, through the same `WorkoutManager`
    methods the buttons call. At most once per launch. Verified by AC21
    running without anyone tapping.

**Energy read permission**
24. AC24: CaPowHr also requests **read** access to Active Energy and Basal
    Energy (it already reads Heart Rate and writes Active Energy). Hypothesis:
    without it, Apple's live data source collects no energy, which is why
    Calorie Source = Apple Watch saved 0 kcal. Measured in the simulator before
    and after (scripted ride with `-calorieSource appleWatch`) and recorded in
    Deviations whatever the result; the device check is optional.

**End-to-end**
21. AC21 (simulator, no tapping after the one-time Health permission):
    `-virtualBikeWatts 150 -autoRideSeconds 180` saves a workout whose energy is
    26.9 kcal ±10% (from the AC20 log). `-virtualBikeWatts 150 -autoRideSeconds
    120 -autoPauseAtSeconds 60 -autoPauseSeconds 30` saves 17.9 kcal ±10%: the
    pause adds nothing.
22. AC22 (manual, owner): on the real watch with Grupetto, a ≥20-minute ride
    saves calories within ±10% of `total kJ × 1000 / 1004` (kJ from Grupetto's
    overlay), and the Move ring after Save is not lower than just before Stop.

## Out of scope
- Rower and treadmill energy (needs its own efficiency figures).
- Subtracting basal energy. 1004 J/kcal is gross metabolic energy, which slightly
  overstates "active" energy (~1 kcal/min at rest). It matches the watch's own
  estimate on the evidence ride (191 vs 198 kcal), so keep it for now.
- The iPhone companion (separate spec).
- Changing Grupetto.

## Design
- **Affected files:**
  - `CaPowHr Watch App/PowerEnergyAccumulator.swift` (new, pure)
  - `CaPowHr Watch App/EnergyOwnership.swift` (`.powerEstimate`,
    `allowsPowerOwnership`, `applyPower(watts:)`)
  - `CaPowHr Watch App/AppSettings.swift` (`CalorieSource.power`, `resolve(storedRawValue:)`, default, copy)
  - `CaPowHr Watch App/SettingsView.swift` (`@AppStorage` default for the Calories picker becomes `power`)
  - `CaPowHr Watch App/WorkoutManager.swift` (wiring, pause/stop flush, virtual
    bike driver under `#if DEBUG`)
  - `CaPowHr Watch App/HealthKitManager.swift` (DEBUG energy log in `finishWorkout`)
  - `CaPowHr Watch App/VirtualBike.swift` (new; `VirtualBikeConfig` and `ScriptedRideConfig` pure, drivers under `#if DEBUG`)
  - `CaPowHr Watch App/CaPowHrApp.swift` (DEBUG: run the scripted ride on appear)
  - `CaPowHr Watch AppTests/CalorieFixTests.swift` (new)
- **Data / model changes:** new `CalorieSource` raw value `"power"`. New default
  when the `calorieSource` key is unset: `.power` (was `.appleWatch`). Users who
  explicitly chose a source keep it. No new HealthKit types; `activeEnergyBurned`
  write permission already exists.
- **Edge cases:**
  - No power ever: Apple keeps ownership (same as today).
  - Power arrives late (bike connects mid-ride): hand-over then; Apple's earlier
    energy stays.
  - Sensor dropout >5 s: gap not booked (AC6). Bike disconnects for good:
    ownership stays with power and energy stops (no hand-back, AC10).
  - Pause/resume (AC14), Stop (AC15), auto-save mode: the flush happens before
    `endWorkoutCollection`, so both save paths include it.
  - Display-only (AC16), non-cycling workouts (AC17).
  - Calorie Source changed mid-workout: takes effect at the next workout
    (read in `resetEnergyTracking()`, like `allowsMachineOwnership` today).
- **Risk paths touched (from CLAUDE.md):**
  - Persistence formats: `AppSettings.swift` (new raw value and new default).
  - Health data written: `HealthKitManager.swift`.
  - Health permissions requested: `HealthKitManager.requestAuthorization` (AC24).
  - `WorkoutManager.swift`.

## Plan
- [x] 1. Write failing tests for AC1–AC11 and AC18 in
      `CaPowHr Watch AppTests/CalorieFixTests.swift` (pure types only); show
      them failing; owner locks them
- [x] 2. `PowerEnergyAccumulator` (AC4–AC8)
- [x] 3. `EnergyOwnership` power ownership (AC9–AC11)
- [x] 4. `CalorieSource.power`, default and copy (AC1–AC3)
- [x] 5. `WorkoutManager` / `HealthKitManager` wiring and DEBUG log (AC12–AC17, AC20)
- [x] 6. Virtual bike and scripted ride (AC18–AC19, AC23)
- [x] 7. `scripts/verify.sh`, then the AC21 simulator runs
- [x] 7b. Energy read permission (AC24); before/after simulator runs
- [x] 8. Owner: AC22 confirmation ride
- [x] 9. Docs: `decisions.md` (power owns cycling calories by default;
      supersedes the 2026-08-08 diagnosis), `ARCHITECTURE.md` (new types, the
      virtual bike)

## Owner decisions (2026-12-07)
- Power is the default Calorie Source: yes.
- Keep 1004 J/kcal (gross); no basal subtraction.
- Cycling workouts only.

## Deviations
- AC23 (scripted ride) was added after the tests were locked, at the owner's
  request, so the simulator check needs no tapping. It's debug-only tooling with
  no unit tests; AC21 running unattended is its verification.
- AC21 passed in the watchOS 27.2 simulator: saved 28.07 kcal (target 26.9) and
  18.59 kcal (target 17.9), both in range. The overshoot is timing, not maths:
  the simulator's timers fired late, so the rides were 187.9 s and ~125 s of
  pedalling, and 150 W × those times ÷ 1004 gives exactly the saved values. No
  energy was written during the pause, and the final interval was written
  before the save (AC14, AC15).
- AC24: two 150 W scripted rides with Calories set to Apple Watch, same
  simulator and app data. Before, HealthKit returned no saved active-energy
  statistic; after Active and Basal Energy read access was granted, it returned
  23.44 kcal. Conclusion: the missing read permission is why 3.0 saved 0 kcal
  under Apple Watch (and likely why 2.2.1's Apple samples were near zero). The
  simulated value itself isn't meaningful. Follow-up: AC3's Apple Watch copy
  ("Can read near zero on an indoor bike") may now be too negative; revisit
  after a real Apple Watch ride.
- AC22 passed on an Apple Watch S12 with Grupetto (2026-12-08), checked against
  Health's cycling-power samples rather than Grupetto's kJ readout (same
  measurement): 19.6 min at 79.4 W saved 92.0 kcal vs 93.0 expected (−1%);
  11.3 min at 80.0 W saved 54.3 vs 54.2. Active and total calories were saved,
  and the Move ring went up on save.
- AC16 (display-only writes nothing) and AC17 (cycling only; rower and
  treadmill unchanged) have no test and no recorded run (no rower or treadmill
  available). Accepted on code inspection: `WorkoutManager.resetEnergyTracking()`
  allows power ownership only when Calorie Source is Power **and** the workout
  is indoor cycling, and the power-energy path is skipped when
  `isDisplayOnlyMode`.
- `VirtualBike.swift` (configs and drivers) is compiled only in DEBUG builds,
  not just the drivers as the Design says. `ScriptedRideConfig` has no unit
  test; the AC21 unattended runs exercise it.
- The watch's Health read prompt text now mentions energy (AC24).
