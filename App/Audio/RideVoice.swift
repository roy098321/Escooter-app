import CorckieCore
import Foundation
import UIKit

/// F-19 / F-22 (P6-3 chunk 3): turns the live ride into sounds. Once a second `RecorderService` hands over the live input and screen;
/// this opens the ride audio session, plays the start / end / arrival sounds and the P-4 warnings that `LiveVoiceDirector` decides.
/// Main thread only.
final class RideVoice {
    static let shared = RideVoice()

    private var director = LiveVoiceDirector()
    private var on = false
    private var riding = false
    private var arrivalPlayed = false
    private var recentPctPerKm: Double?
    private var reservePct = T.t80ReserveDefaultPct
    /// F-35: "Riding to Uni, 8 km." once after the start and after a change at a stop
    private var announcer = DestinationAnnouncer()
    /// F-22: the followed route's usual %/km (set when the route is picked up at ride start)
    var usualRoutePctPerKm: Double?
    /// V-U1 (batch 3): Level 1 / Level 2 lines of the followed route (nil = the rider's recent rides)
    var routeUsageLines: UsageLines?
    private var recentUsageLines = UsageLines.newRider
    /// Hotfix 03: the followed route's past rides point by point and TODAY's estimate (the time the Where-to chip promised), s
    var routeHistory: RouteHistory?
    var todayS: Double?
    /// H3: the followed route's destination name (the place's own name when it has one)
    var routeName: String?
    /// V09: the learned power limit, and the destination's own place name (arrival line)
    var powerLimitPct: Int?
    var arrivalPlace: String?
    /// V09 timing: the followed route's usual stops; the distance to each one at the last second (to tell ahead from behind)
    var usualStops: [GeoPoint] = [] { didSet { stopDist = [:] } }
    private var stopDist: [Int: Double] = [:]
    private var v09 = V09Director()
    private var noGpsLine = NoGpsLine()
    private var arrivalLine = ArrivalLineTracker()
    private var lastPos: (lat: Double, lon: Double)?
    private var course: Double?
    private var lastPct: Double?
    /// Batch 4: the ride km at the last second (N4-14: no arrival line under 2 km) and the destination name as it stands (the arrival
    /// line names it when it was announced)
    private var lastRideKm = 0.0
    private var destinationName: String?
    /// N4-2 B: the riding ask's stretch (Settings → Riding ask cue, off by default)
    private var askCue: AskCue?
    /// Hotfix 03: Wh per 1 % for the sag-proof level (nil = the prior)
    private var whPerPct: Double?
    /// The Start button already played the start sound (and the A3 transition) this moment
    private(set) var startTappedAt: Date?

    private init() {}

    /// Home -> Start: the sound, the firm tap and the animation start in the same frame
    func startTapped() {
        startTappedAt = Date()
        SoundPlayer.shared.play(Self.reduceMotion ? .rideStartShort : .rideStart)
        Task { @MainActor in Haptics.success() }     // N7-8: ride started
    }

    static var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    func update(_ input: LiveInput, screen: LiveScreenState, at t: Double, database: AppDatabase?) {
        let active = input.phase == .starting || input.phase == .riding
        if active, !on {
            on = true
            riding = false
            arrivalPlayed = false
            director.beginRide()
            v09 = V09Director()
            noGpsLine = NoGpsLine()
            arrivalLine.reset()
            lastRideKm = 0
            destinationName = nil
            askCue = AskCueSettings.isOn ? RidingAskState.cue : nil
            // Batch 4: picked up after a relaunch: nothing already said is said again (B87, B89)
            let battery = RideBatteryService.shared
            if battery.resumed {
                v09.resumedAfterRelaunch()
                announcer.reset()
                announcer.resume(saidKey: battery.announcedKey)
            }
            if battery.arrivedSaid {
                arrivalLine.markSaid()
                v09.muteAfterArrival()
            }
            lastPos = nil
            course = nil
            whPerPct = database.map { CalibrationUpdater.current($0).whPerPct }
            if let db = database {
                let overview = BatteryOverview.load(db, currentPct: input.scooterBatteryPct, connected: true)
                recentPctPerKm = overview.range?.pctPerKm
                // A-14 / A-15: the rate for km left (a level is needed to load it; the tile and the voice pass their own level)
                LiveRange.shared.load(BatteryOverview.load(db, currentPct: input.scooterBatteryPct ?? 50, connected: true))
                reservePct = overview.reservePct
                recentUsageLines = RouteFollowLoader.recentUsageLines(database: db)
            } else {
                recentPctPerKm = nil
            }
            SoundPlayer.shared.beginRideSession()
        } else if !active, on {
            on = false
            // V09 arrival line without a saved place: at the ride end, "Arrived, battery at X percent"
            // N4-12 / N4-14: the one smoothed level; not for a ride that will be discarded or a short hop; names the announced destination
            if riding, V09Settings.isOn,
               let m = arrivalLine.rideEnded(pct: lastPct, rideKm: lastRideKm, announced: announcer.wasAnnounced ? destinationName : nil) {
                say(m)
            }
            if riding { SoundPlayer.shared.play(.rideEnd) }
            SoundPlayer.shared.endRideSession(after: riding ? 3.0 : 0)
            riding = false
            usualRoutePctPerKm = nil
            routeUsageLines = nil
            routeHistory = nil
            todayS = nil
            routeName = nil
            usualStops = []
            return
        }
        guard active else { return }
        if input.phase == .riding, !riding {
            riding = true
            // a ride that started by itself (no tap): the same sound with the live view's appearance
            if Date().timeIntervalSince(startTappedAt ?? .distantPast) > 10 {
                SoundPlayer.shared.play(Self.reduceMotion ? .rideStartShort : .rideStart)
            }
        }
        guard input.phase == .riding else { return }

        var route: LiveVoiceInput.RouteLive?
        if let p = screen.routeProgress, let usual = usualRoutePctPerKm {
            route = LiveVoiceInput.RouteLive(name: p.name, routeKm: p.routeKm, alongKm: p.alongKm, usualPctPerKm: usual)
        }
        let voice = LiveVoiceInput(t: t, pct: input.scooterBatteryPct, tempC: input.scooterTempC,
                                   rideKm: (input.rideDistanceM ?? 0) / 1000, recentPctPerKm: recentPctPerKm,
                                   reservePct: reservePct, route: route)
        // V09 on: its engine lines replace the old "Motor hot."
        for u in director.update(voice) where !(V09Settings.isOn && u.alerts == [.motorHot]) { SoundPlayer.shared.warn(u) }

        if screen.arrived, !arrivalPlayed {
            arrivalPlayed = true
            SoundPlayer.shared.play(.arrival)
            let level = input.smoothedBatteryPct ?? input.scooterBatteryPct
            if V09Settings.isOn, arrivalPlace != nil,
               let m = arrivalLine.arrived(place: arrivalPlace, pct: level, rideKm: (input.rideDistanceM ?? 0) / 1000) {
                say(m)
                arrivedNow()
            }
        }
        // B89 / B91: every spoken battery number from the one smoothed level
        if let l = input.smoothedBatteryPct ?? input.scooterBatteryPct { lastPct = l }
        lastRideKm = (input.rideDistanceM ?? 0) / 1000
        // N4-2 B: on reaching the ask's stretch, once (the rider switched it on)
        if var cue = askCue, let lat = input.lat, let lon = input.lon {
            if cue.update(position: GeoPoint(lat: lat, lon: lon), speedKmh: screen.tiles.speedKmh.map(Double.init)) {
                SoundPlayer.shared.say(cue.line)
                Log.info(source: "voice", "N4-2: said \"\(cue.line)\"")
            }
            askCue = cue
        }
        guard V09Settings.isOn else { return }
        // N13-6: said once, the phone may be in a pocket
        if noGpsLine.update(gpsSilentS: input.secondsWithoutGps, gpsOffOnPurpose: input.phoneGpsOff, at: t) {
            SoundPlayer.shared.say(NoGpsLine.line)
            Log.info(source: "voice", "N13-6: said \"\(NoGpsLine.line)\"")
        }
        if let lat = input.lat, let lon = input.lon {
            if let p = lastPos {
                let a = GeoPoint(lat: p.lat, lon: p.lon), b = GeoPoint(lat: lat, lon: lon)
                if Geo.distanceM(a, b) >= 8 { course = Self.bearing(a, b); lastPos = (lat, lon) }
            } else {
                lastPos = (lat, lon)
            }
        }
        let v = V09Input(t: t, pct: input.scooterBatteryPct, tempC: input.scooterTempC, rideKm: (input.rideDistanceM ?? 0) / 1000,
                         speedKmh: Double(screen.tiles.speedKmh ?? 0), courseDeg: course,
                         usualPctPerKm: usualRoutePctPerKm ?? recentPctPerKm, reservePct: reservePct,
                         routeKm: screen.routeProgress?.routeKm, alongKm: screen.routeProgress?.alongKm,
                         elapsedS: input.rideElapsedS ?? 0, remainingS: screen.remainingS, powerLimitPct: powerLimitPct,
                         recordingProblem: input.phoneMode || input.formatChanged, usualStopAheadM: stopAhead(input.lat, input.lon),
                         powerW: input.scooterPowerW, currentA: input.scooterCurrentA, whPerPct: whPerPct,
                         history: routeHistory, todayS: todayS, placeName: startPlace,
                         utcOffsetMin: TimeZone.current.secondsFromGMT() / 60)
        var vi = v
        vi.usageLines = usualRoutePctPerKm != nil ? (routeUsageLines ?? recentUsageLines) : recentUsageLines
        // Batch 4 (D-PR-09): the ride's one smoothed level and its 10 % rule (shared with the dashboard and the map)
        if let level = input.smoothedBatteryPct {
            vi.levelPct = level
            vi.levelStartPct = RideBatteryService.shared.startPct
            vi.tensReached = RideBatteryService.shared.reachedNow
        }
        // A-15: km left, the same number as the live battery tile (A-14)
        vi.scooterLive = input.scooterLinked         // N13-6
        vi.gpsSilentS = input.secondsWithoutGps      // N13-5: no arrival battery without GPS
        vi.kmLeft = LiveRange.shared.km(levelPct: input.smoothedBatteryPct ?? input.scooterBatteryPct)
        for m in v09.update(vi) { say(m, numbers: v09.numbers) }
    }

    /// V09 timing: the nearest usual stop that is getting closer (ahead), m; nil = none known
    private func stopAhead(_ lat: Double?, _ lon: Double?) -> Double? {
        guard let lat, let lon, !usualStops.isEmpty else { return nil }
        let here = GeoPoint(lat: lat, lon: lon)
        var best: Double?
        for (i, s) in usualStops.enumerated() {
            let d = Geo.distanceM(here, s)
            if let before = stopDist[i], d < before - 1, d > 30, best == nil || d < best! { best = d }
            stopDist[i] = d
        }
        return best
    }

    /// N4-10 (B89): "Arrived" was said: no more battery lines for this ride, also after a relaunch
    private func arrivedNow() {
        v09.muteAfterArrival()
        RideBatteryService.shared.noteArrived()
    }

    /// V09: one line on the warnings' channel (no ping), logged with the numbers behind it (Hotfix 03)
    private func say(_ m: V09Message, numbers: V09Numbers? = nil) {
        switch m {
        case .turnBackSoon: SoundPlayer.shared.cue(.level2Tone, then: m.line)       // N8-4: soft tone first
        case .turnBackNow: SoundPlayer.shared.cue(.batteryPing, then: m.line)       // N8-4: ping-ping (the one warning sound)
        default: SoundPlayer.shared.say(m.line)
        }
        var why = ""
        if let n = numbers {
            func f(_ x: Double?) -> String { x.map { String(format: "%.1f", $0) } ?? "-" }
            why = " [km \(f(n.rideKm)) along \(f(n.alongKm)) live \(f(n.livePct)) level \(f(n.levelPct)) start \(f(n.startPct))"
                + " arrival \(f(n.arrivalPct))\(n.stable ? " steady" : "") late \(f(n.lateS)) s]"
        }
        Log.info(source: "voice", "V09: said \"\(m.line)\"" + (m.urgent ? " (urgent)" : " (at a good moment)") + why)
        // the ride summary compares it with what really happened
        var n = numbers ?? V09Numbers()
        if n.t == 0 { n.t = Date().timeIntervalSince1970 }
        V09LineLog.add(V09SaidLine(m, numbers: n), db: AppModel.shared.database)
    }

    /// H3: the start line names the destination of the known route (nil = no route: no start line)
    private var startPlace: String? { todayS == nil ? nil : (arrivalPlace ?? routeName) }

    /// Compass bearing a → b, degrees
    static func bearing(_ a: GeoPoint, _ b: GeoPoint) -> Double {
        let dLon = (b.lon - a.lon) * .pi / 180
        let la = a.lat * .pi / 180, lb = b.lat * .pi / 180
        let y = sin(dLon) * cos(lb)
        let x = cos(la) * sin(lb) - sin(la) * cos(lb) * cos(dLon)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Developer: every V09 message once, one after the other (no ride needed)
    func playAllV09() {
        for (i, m) in V09Message.samples.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 4.5) { SoundPlayer.shared.say(m.line) }
        }
    }

    /// F-35: once a second after `update`: the destination as it stands (key, name, distance left); speaks the line when the announcer says so
    func destination(key: String?, name: String?, distanceM: Double?, riding: Bool, at t: Double) {
        if key != nil { destinationName = name }
        guard announcer.update(riding: on && riding, key: key, at: t), let name else { return }
        RideBatteryService.shared.noteAnnounced(key)   // N4-7 (B87): remembered for this ride across a relaunch
        // H3: on a known route with voice energy updates on, V09 says the full start line instead
        if announcer.lastWasStart, V09Settings.isOn, todayS != nil { return }
        let line = DestinationLive.ridingLine(name: name, distanceM: distanceM)
        SoundPlayer.shared.say(line)
        Log.info(source: "voice", "F-35: said \"\(line)\"")
    }

    /// F-35: another destination was picked at a stop: the F-22 check starts over for it, and the arrival sound can play for it
    func destinationChanged(usualPctPerKm: Double?, usageLines: UsageLines? = nil) {
        usualRoutePctPerKm = usualPctPerKm
        routeUsageLines = usageLines
        director.destinationChanged()
        arrivalPlayed = false
    }
}

/// N4-2 B: Settings → Sounds → Riding ask cue (off by default, P-4)
enum AskCueSettings {
    private static let key = "corckie.asks.cueOn"
    static var isOn: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

/// V09: Settings → Sounds → Voice energy updates (on by default)
enum V09Settings {
    private static let key = "corckie.v09.on"
    static var isOn: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}
