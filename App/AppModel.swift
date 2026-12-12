import CorckieCore
import Foundation
import Observation
import UIKit

/// Composition root · ARCHITECTURE §2.2 #18: creates the real (or simulated) sources once
/// and hands them to the screens.
@Observable
final class AppModel {
    static let shared = AppModel()

    let scooter = ScooterLink()
    let simulator = SimulatorRunner()
    /// The real link's live path: decoder → plausibility → totals (same pipeline as the simulator)
    private(set) var live = ScooterPipeline()
    /// The one database (DATA_MODEL); nil only when opening failed
    private(set) var database: AppDatabase?
    /// What the screens read: the simulator's temporary database while a simulation is active (M1-15), else the real one
    var displayDatabase: AppDatabase? { ScreenSimulator.shared.database ?? database }
    /// A tab another part of the app asks for (the weekly notification opens Stats = 3); RootView takes it and clears it
    var requestedTab: Int?
    /// V-U2 (batch 3): the battery decay notice was tapped; RootView shows the report and clears it
    var showBatteryReport = false
    /// V4: "Data update failed · Send report" instead of running on half-migrated data
    private(set) var databaseError: String?

    /// B50: the scooter reports full for a few seconds after power-on; the % on Home, the Scooter tab, the battery page, the last-seen log and the
    /// "Scooter on" notification is the settled one (`BootSettle`). Starts again at every connection.
    /// B54: the settle runs inside the pipeline (on the B56 flip-filtered value), so the ride's start / end get it too.
    var bootSettle: BootSettle { live.batterySettle }
    /// the battery % to show: nil while the boot reading settles
    var settledBatteryPct: Int? { bootSettle.displayPct }

    @ObservationIgnored private let started = Date()
    @ObservationIgnored private var launched = false
    @ObservationIgnored private var fingerprintSaved = false
    /// N11-2: the scooter whose fingerprint was saved (another Garage scooter connecting saves its own)
    @ObservationIgnored private var fingerprintSavedFor: String?
    /// N12-12: the last whole-km total kept, and whose it is
    @ObservationIgnored private var lastTotalKm: (id: String?, km: Int)?

    private init() {}

    /// Called at every launch, also when iOS relaunches the app in the background for the
    /// scooter: the Bluetooth central must exist with the same restore ID straight away.
    func launch(options: [UIApplication.LaunchOptionsKey: Any]?) {
        guard !launched else { return }
        launched = true
        FieldChecks.shared.appLaunched()
        wireScooter()
        RouteFollowLoader.leftOutLog = { Log.info(source: "voice", $0) }   // hotfix 04 (B71): a past ride left out of a route history
        RecorderService.shared.start()      // M1-09: the 1-s tick runs from launch (also a background relaunch)
        // After a phone restart iOS can relaunch the app for the scooter BEFORE the first
        // unlock, when files and settings can't be read yet (c5). The Bluetooth part starts
        // now; everything that reads or writes data waits until it's readable.
        if UIApplication.shared.isProtectedDataAvailable {
            dataBecameAvailable()
        } else {
            NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
                self?.dataBecameAvailable()
            }
        }
        let relaunchedForBluetooth = options?[.bluetoothCentrals] != nil
        Diary.shared.start(relaunchedForBluetooth: relaunchedForBluetooth)   // B81
        if relaunchedForBluetooth { Log.info(source: "launch", "Relaunched by iOS for the scooter") }
        if scooter.hasKnownScooter || relaunchedForBluetooth {
            scooter.start()
        }
    }

    @ObservationIgnored private var dataReady = false

    private func dataBecameAvailable() {
        guard !dataReady else { return }
        dataReady = true
        CheckResults.shared.loadIfPossible()
        scooter.loadEventsIfPossible()
        openDatabase()
        // B24: once after the update, the stored rides get their places and the ways back their routes (a9: no row is removed)
        if let db = database, !db.isReadOnly {
            do { try RouteRelink.runOnce(database: db) { Log.info(source: "routes", $0) } } catch {
                Log.error(source: "routes", "Re-link of stored rides: \(error.localizedDescription)")
            }
            // B61: saved routes point at the saved place their end falls inside (one Where to? row per destination)
            do {
                let n = try RouteRelink.linkRouteEnds(database: db)
                if n > 0 { Log.info(source: "routes", "B61: \(n) saved route(s) linked to the place they end in") }
            } catch {
                Log.error(source: "routes", "B61 route-end link: \(error.localizedDescription)")
            }
        }
        // N11-2 Garage: the photo follows its scooter; the list starts from the scooters already on the phone (once)
        GarageService.onSwap = { ScooterPhotoStore.swap(from: $0, to: $1) }
        if let db = database, !db.isReadOnly {
            GarageService.bootstrap(db)
            scooter.setGarage(GarageService.connectableIds(db))
        }
        if let db = database, !db.isReadOnly { RecorderService.shared.attach(db) }
        OutsideDataService.shared.refresh(database: database, reason: "app open")
        if let db = database { _ = try? RetentionService.run(db) }
        CrashCatcher.shared.start()
        ErrorLog.shared.trim()
        InstallChecks.run(database: database, error: databaseError)
        FieldChecks.shared.dataAvailable()
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { _ in
            PermissionsCheck.shared.refresh()
            FieldChecks.shared.checkDeliveredNotification()
            Notifier.shared.appBecameActive()
            IdleBatteryLog.recordIfIdle()
            OutsideDataService.shared.refresh(database: AppModel.shared.database, reason: "app open")
        }
        PermissionsCheck.shared.refresh()
        IdleBatteryLog.recordIfIdle()
        Task { @MainActor in ChargeTimer.shared.start() }   // F-31: a charge that was running when the app closed
    }

    /// Opens (and if needed migrates) the database before anything else (DATA_MODEL V1).
    func openDatabase() {
        guard database == nil, databaseError == nil else { return }
        do {
            database = try AppDatabase.openShared(build: AppInfo.build)
            if let copy = database?.preMigrationCopy {
                Log.info(source: "store", "Copy before migration: \(copy.lastPathComponent)")
            }
        } catch {
            databaseError = error.localizedDescription
        }
    }

    private func wireScooter() {
        scooter.connectHandlers.append { [weak self] inBackground in
            guard let self else { return }
            self.loadBatteryDetector()                   // B56b: this scooter's flip history, before its first reading
            self.applyPackSize()                         // hotfix .07: this scooter's battery size for the G500 % countdown
            ByteWatchStore.shared.connected()            // B102 (.05): the watch log logs this connection's first values
            Task { @MainActor in for _ in 0..<30 where ChargeTimer.shared.charging { try? await Task.sleep(nanoseconds: 2_000_000_000); ChargeTimer.shared.tick() } }   // F-31: the real % ends the charge timer
            self.live.handle(TimedScooterEvent(t: self.seconds(), event: .connected))
            RecorderService.shared.scooterConnected(at: Date())
            ConnectionWatch.shared.connected()          // B34: the phone's location as the scooter's last-seen spot
            CheckResults.shared.passOnce("b1", "Connected to the scooter")
            if inBackground {
                CheckResults.shared.passOnce("c1", "Connected while the app was in the background")
                PhoneSensors.shared.start(fromWake: true)
            }
            FieldChecks.shared.scooterConnected(inBackground: inBackground)
            C8Recorder.shared.linkUp(at: Date())
            if ScreenSimulator.shared.running { ScreenSimulator.shared.stop(reason: "Stopped: the real scooter connected") }
            if self.simulator.running {
                self.simulator.stop(reason: "Stopped: the real scooter connected")
            }
        }
        scooter.disconnectHandlers.append { [weak self] reason in
            guard let self else { return }
            self.live.handle(TimedScooterEvent(t: self.seconds(), event: .disconnected))
            RecorderService.shared.scooterDisconnected(at: Date())
            LastSeen.note(batteryPct: self.bootSettle.displayPct, force: true)
            self.saveBatteryDetector()                   // B56b
            ConnectionWatch.shared.disconnected(odoKm: self.live.frame?.odometerKm)   // B34
            FieldChecks.shared.scooterDisconnected(reason: reason)
            C8Recorder.shared.linkDown(at: Date())
        }
        scooter.packetHandlers.append { [weak self] bytes, time, background in
            guard let self else { return }
            PacketLog.shared.add(bytes, at: time, background: background)
            ByteWatchStore.shared.packet(bytes, at: time)   // B102 (.05): quiet watch log (G500 only, on change)
            RecorderService.shared.packet(bytes, at: time)
            PhoneSensors.shared.notePacket(at: time)
            C8Recorder.shared.packet(bytes, at: time, background: background)
            self.live.handle(TimedScooterEvent(t: time.timeIntervalSince(self.started), event: .packet(bytes)))
            self.evaluateScooterChecks()
            // B50 / B54: no false 100 % from the boot reading in the last-seen log, the notification or the screens (settled in the pipeline)
            LastSeen.note(batteryPct: self.bootSettle.displayPct)
            ConnectionWatch.shared.packet(odoKm: self.live.frame?.odometerKm)         // B34 / B35: once per connection
            // B27: the "Scooter on · N%" text takes the % only from a packet A just received on this connection
            let fresh = GoingForARideContent.liveBatteryPct(self.live.frame, now: self.live.now)
            FieldChecks.shared.packet(batteryPct: fresh != nil ? self.bootSettle.notifyPct : nil)
        }
    }

    private func seconds() -> Double { Date().timeIntervalSince(started) }

    // MARK: B56b battery flip filter, per scooter

    private var batteryDetectorKey: String { "corckie.b56.flips." + (scooter.knownPeripheralID ?? "scooter") }

    /// The stored flip history of this scooter goes into both pipelines (screens and Recorder), so the filter is on from
    /// the first reading of a scooter that flips, and never on for one that doesn't.
    private func loadBatteryDetector() {
        let d = BatteryFlipDetector.parse(UserDefaults.standard.string(forKey: batteryDetectorKey))
        live.setBatteryDetector(d)
        let recorder = RecorderService.shared.recorder
        Task { await recorder.setBatteryDetector(d) }
        Log.info(source: "battery", "Battery flip filter: \(d.line)")
    }

    /// Hotfix .07: the rider's battery size goes to both pipelines, but only when the Garage's active scooter is the connected
    /// one (right after a switch the setting may still be the other scooter's); otherwise the model table's pack is used.
    func applyPackSize() {
        let active = GarageService.registry(database).activeId
        let connected = scooter.knownPeripheralID
        let ah: Double? = (active != nil && active == connected) ? BatterySettings.riderPackAh(database) : nil
        live.setPackAh(ah)
        let recorder = RecorderService.shared.recorder
        Task { await recorder.setPackAh(ah) }
    }

    /// N12-12: a scooter that sends its total only in whole km (Teverun): kept for the service book, once per km
    private func noteTotalKm() {
        guard let km = live.frame?.totalKm, let db = database else { return }
        let id = scooter.knownPeripheralID
        guard id != nil, lastTotalKm?.id != id || lastTotalKm?.km != km, GarageService.registry(db).activeId == id else { return }
        SettingsValue.set(db, "scooter.totalKm", String(km))
        lastTotalKm = (id, km)
    }

    private func saveBatteryDetector() {
        let d = live.batteryFilter.detector
        UserDefaults.standard.set(d.json, forKey: batteryDetectorKey)
        Log.info(source: "battery", "Battery flip filter saved: \(d.line)")
    }

    /// b2–b4, c2: evaluated as packets arrive.
    private func evaluateScooterChecks() {
        let results = CheckResults.shared
        if live.packets >= 30, results.status("b2") == .pending, let f = live.frame,
           let v = f.voltage, let pct = f.batteryPct, let speed = f.speedKmh {
            let voltsOK = f.layout.voltageRange.contains(v)     // hotfix .07: the pack's own range (T05 is the G100's)
            let pctOK = pct >= 0 && pct <= 100
            let ignored = live.plausibility.ignoredReadings
            let ok = voltsOK && pctOK && speed >= 0 && ignored == 0
            let temp: String = f.temperatureC.map { String(format: "%.0f °C", $0) } ?? "— °C (no reading yet)"
            let values: String = String(format: "%.1f km/h · %ld%% · %.2f V", speed, pct, v)
            let gear = "gear \(f.gear ?? 0) (cap \(f.capKmh ?? 0))"
            let note = "\(values) · \(temp) · \(gear) · ignored \(ignored)"
            results.set("b2", ok ? .pass : .fail, note)
        }
        let info = scooter.deviceInfo
        noteTotalKm()
        // N12-12: a beta scooter whose radio gives no firmware text is still added to the Garage, once its data is read
        let noFingerprint = live.frame?.layout.beta == true && live.packets >= 60
        // B03: keep the fingerprint in the `scooter` table, so exports after a relaunch have it
        if !fingerprintSaved || fingerprintSavedFor != scooter.knownPeripheralID, scooter.connected, scooter.hasKnownScooter, (info.firmware != nil && info.software != nil) || noFingerprint, let db = database {
            do {
                // A-13: the card name is the model name ("RND G100"), not the Bluetooth name "G2"
                // N11-5: no model known yet -> keep the name already saved instead of assuming the G2's model
                let saved = ScooterRecord.latest(in: db).flatMap { $0.id == scooter.knownPeripheralID ? $0.name : nil }
                let model = scooter.foundModel ?? saved ?? KnownScooters.modelName(advertisedName: nil, makerTagged: false)
                let id = scooter.knownPeripheralID ?? "scooter"
                try ScooterRecord.save(id: id, name: NewRider.cardName(foundModel: model),
                                       chip: info.model, firmware: info.firmware, software: info.software, in: db)
                fingerprintSaved = true
                fingerprintSavedFor = scooter.knownPeripheralID
                // N11-2 Garage: an unknown scooter is added (named after its model) and the connected one becomes the active one
                if GarageService.connected(id: id, model: NewRider.cardName(foundModel: model), db) {
                    Log.info(source: "garage", "New scooter added to the Garage: \(model)")
                }
                scooter.setGarage(GarageService.connectableIds(db))
                applyPackSize()                          // hotfix .07: the Garage may have just switched to this scooter
            } catch {
                Log.error(source: "store", "scooter fingerprint: \(error.localizedDescription)")
                fingerprintSaved = true
                fingerprintSavedFor = scooter.knownPeripheralID
            }
        }
        if results.status("b3") == .pending, info.firmware != nil, info.software != nil {
            // hotfix .07: compared only with the baseline of the same model (the G500 was warned against the G100's firmware)
            if let base = ScooterModels.firmwareBaseline(model: scooter.foundModel), let change = info.change(from: base) {
                results.set("b3", .info, change)
                Log.warning(source: "scooter", change)
            } else {
                results.set("b3", .pass, info.fingerprint)
            }
        }
        if live.packets >= 20, results.status("b4") == .pending {
            let denied = scooter.deniedSeen.isEmpty ? "none offered" : scooter.deniedSeen.joined(separator: ", ")
            results.set("b4", .pass, "Subscribed to the data stream only; untouched command / firmware services: \(denied); the app has no write code")
        }
        if scooter.packetsInBackground >= 100 {
            results.passOnce("c2", "\(scooter.packetsInBackground) packets while locked")
        }
    }
}

/// a1, a3, a4, a6 at every launch.
enum InstallChecks {
    static func run(database: AppDatabase?, error: String?) {
        let results = CheckResults.shared
        let defaults = UserDefaults.standard
        results.passOnce("a1", "Opened build \(AppInfo.versionLine) on \(Date().formatted(date: .abbreviated, time: .shortened))")
        // a3: SideStore (free account) appends the team ID: com.corckieapp.app.<TEAMID> (P4 F11)
        let base = "com.corckieapp.app"
        let id = AppInfo.bundleID
        if id == base {
            results.set("a3", .pass, id)
        } else if id.hasPrefix(base + ".") {
            results.set("a3", .pass, "\(base) + SideStore team suffix .\(id.dropFirst(base.count + 1))")
        } else {
            results.set("a3", .fail, id)
        }
        FuelPriceSetting.ensureDefault(database: database)
        CalibrationUpdater.refreshAtOpen(database)
        BatteryDecayService.check(database)          // V-U2: a level reached since the last look (never during a ride)

        // u2 (M1-01, F-30b): the version is a release name (101.251026.00) and the decided thresholds (T101 margin; the SLOW limit T99 went with the SLOW warning, P-4)
        let thresholdsOk = T.t101SafetyMarginShare == 0.10
        let line = "Version \(AppInfo.version) \u{00B7} margin +\(Int((T.t101SafetyMarginShare * 100).rounded()))%"
        results.set("u2", thresholdsOk && ReleaseName.isValid(AppInfo.version) ? .pass : .fail, line)

        if let db = database {
            let migrations = (try? db.appliedMigrations())?.joined(separator: ", ") ?? "?"
            results.set("a6", db.isReadOnly ? .fail : .pass,
                        (db.isReadOnly ? "Read-only: data from a newer build · " : "") + "migrations: \(migrations)"
                        + (db.preMigrationCopy != nil ? " · copy made before migrating" : ""))
        } else {
            results.set("a6", .fail, error ?? "Database not open")
        }

        // a4: the app bundle moves to a new folder on every install / update / SideStore refresh.
        // a4 compares the database's install ID and launch count with what the previous
        // launch saw; it decides when the build number or the bundle folder changed.
        let path = Bundle.main.bundlePath
        let lastPath = defaults.string(forKey: "corckie.lastBundlePath")
        let lastBuild = defaults.string(forKey: "corckie.lastBuild")
        let lastInstall = defaults.string(forKey: "corckie.lastInstallId")
        let lastLaunches = defaults.integer(forKey: "corckie.lastLaunchCount")
        let reinstalled = (lastBuild != nil && lastBuild != AppInfo.build) || (lastPath != nil && lastPath != path)
        if reinstalled, let meta = database?.meta {
            let sameInstall = lastInstall == nil || lastInstall == meta.installId
            // Builds up to 19 didn't save the launch count: then the database must come from an
            // older build and have been opened before.
            let countKept = lastLaunches > 0
                ? meta.launchCount > lastLaunches
                : meta.launchCount > 1 && meta.createdBuild != AppInfo.build
            let ok = sameInstall && countKept
            let previousBuild: String = lastBuild ?? "?"
            let change: String = lastBuild == AppInfo.build ? "same build \(AppInfo.build) reinstalled" : "build \(previousBuild) → \(AppInfo.build)"
            let install: String = String(meta.installId.prefix(8))
            let wasInstall: String = lastInstall.map { String($0.prefix(8)) } ?? "?"
            let note: String
            if ok {
                note = "Updated (\(change)): install \(install) kept, launches \(lastLaunches) → \(meta.launchCount)"
            } else {
                note = "Updated (\(change)) but the data looks new: install \(install) (was \(wasInstall)), launches \(meta.launchCount) (was \(lastLaunches))"
            }
            results.set("a4", ok ? .pass : .fail, note)
        }
        UpdateCheck.recordUpdate(database: database, reinstalled: reinstalled)
        defaults.set(path, forKey: "corckie.lastBundlePath")
        defaults.set(AppInfo.build, forKey: "corckie.lastBuild")
        Diary.shared.cleanIfDue(database)   // B81: old logs go once a day
        if let meta = database?.meta {
            defaults.set(meta.installId, forKey: "corckie.lastInstallId")
            defaults.set(meta.launchCount, forKey: "corckie.lastLaunchCount")
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AppModel.shared.launch(options: launchOptions)
        BudgetedNotifier.registerBackgroundRefresh()
        ScooterActivityController.shared.installIntents()     // N7-1 / N7-9: the shared ride intents
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        BudgetedNotifier.scheduleBackgroundRefresh()
    }

    /// F-28: portrait everywhere; the full-screen ride charts allow landscape while shown
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationLock.mask
    }
}
