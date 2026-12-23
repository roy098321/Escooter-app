import Foundation

// M1-12: everything the live ride screen decides, pure and unit tested (the SwiftUI view only draws it).
// Safety rules (STATES, CONCEPT C24, M1_PLAN D2): no tab bar and no navigation while a ride is on; speed and
// battery tiles never hidden by a banner; at most one banner, tappable only below 5 km/h; GPS speed greyed and labelled;
// "~N% est." in phone mode; "Ready" (D2): the view opened before the wheel moves shows the map, battery and speed 0, no clock,
// no stop button, and only there can it be closed.
// P-4 (owner, 19 Oct): do not interrupt the rider unless absolutely necessary. No SLOW warning, no live insights, no "Same ride?",
// no prompts and no choice-point prompts in the live view; the only interruptions live in `LiveAlerts`.

public enum LiveMode: String, Equatable, Sendable {
    /// Opened from the "Going for a ride?" notification: no ride yet
    case ready
    /// Stage 1: the ride row exists, the "starting\u{2026}" dot shows, "Not riding" cancels silently
    case starting
    case riding
}

public struct LiveScreenState: Equatable, Sendable {
    public var mode: LiveMode
    public var tiles: LiveState
    public var banner: BannerQueue.Shown?
    public var bannerText: String?
    /// "No GPS" is left out while its banner shows
    public var chips: [LiveChip]
    public var showClock: Bool
    public var clockText: String
    /// Only "Ready" can be closed (to Home); a ride has no back button
    public var canClose: Bool
    public var showHoldToEnd: Bool
    public var showNotRiding: Bool
    /// Phone mode: the path keeps drawing dashed
    public var dashedPath: Bool
    /// No GPS for 10 s: the dot freezes, greyed
    public var dotGreyed: Bool
    /// M2-06: "Work . arrive ~8:56 . 9 min left" while a route is followed
    public var arrival: ArrivalStrip? = nil
    /// M2-08: GPS lost on a followed route: the dot moves by wheel distance and is drawn hollow at `dotOverride`
    public var dotHollow: Bool = false
    public var dotOverride: LivePath.Coord? = nil
    /// F-22: where the followed route stands (km done / km of the route / name); nil without a followed route or while off it
    public var routeProgress: RouteLiveProgress? = nil
    /// The followed route's end is reached (S5 arrival sound once)
    public var arrived: Bool = false
    /// V09: the time still to ride on the followed route, s (LBP-stretched), nil = none
    public var remainingS: Double? = nil
    /// N8-1: the warning lights shown now (at most 3, red first; empty when all is fine)
    public var warnings: [WarningLight] = []
    /// N8-1: an icon may expand into its line (wheel speed 0 for 1 s)
    public var warningsExpandable: Bool = false
    /// N8-3: L2 lights that play the soft tone now
    public var warningTones: [WarningLight] = []
    /// N8-1: lights that never got a slot this ride (for the summary)
    public var warningsNeverShown: Set<WarningLight> = []

    /// N8-1: the banners and chips the strip replaces (the other live banners stay)
    public static let stripBanners: Set<LiveBanner> = [.veryHot, .hot, .disconnected, .noGps, .phoneBatteryLow]
}

public struct RouteLiveProgress: Equatable, Sendable {
    public var name: String
    public var routeKm: Double
    public var alongKm: Double

    public init(name: String, routeKm: Double, alongKm: Double) {
        self.name = name
        self.routeKm = routeKm
        self.alongKm = alongKm
    }
}

public enum LiveScreenLogic {
    /// The full-screen cover is up while a ride is on, or when "Ready" was asked for; the tab bar is never visible then.
    public static func coverShown(phase: RidePhase, readyRequested: Bool) -> Bool {
        phase == .starting || phase == .riding || readyRequested
    }

    public static func clock(_ seconds: Double?) -> String {
        guard let s = seconds, s >= 0 else { return "0:00" }
        let total = Int(s)
        let h = total / 3600
        let m = (total % 3600) / 60
        let sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}

/// The arrival time (epoch seconds) the screen showed when 25 / 50 / 75% of the followed route was done.
public struct EtaMark: Equatable, Sendable {
    public static let percents = [25, 50, 75]
    public var percent: Int
    public var arrivalS: Double
    public var atS: Double

    public init(percent: Int, arrivalS: Double, atS: Double) {
        self.percent = percent
        self.arrivalS = arrivalS
        self.atS = atS
    }
}

/// Keeps the banner queue between updates (about once a second).
public struct LiveScreenDriver: Sendable {
    private var builder = LiveStateBuilder()
    private var banners = BannerQueue()
    private var lastPhase: RidePhase = .idle
    /// N8-1 / N8-3
    private var strip = WarningStrip()
    private var stripHeat = HeatWatch()
    private var stripDarkDone = false
    private var gearAtCapSince: Double?
    private var follower: RouteFollower?
    private var arrivalDisplay = ArrivalDisplay()
    private var utcOffsetMin = 0
    /// T-00 (prediction log, Q-E): the arrival time shown when the rider passed 25 / 50 / 75% of the followed route
    public private(set) var etaMarks: [EtaMark] = []
    /// LBP (batch 102): the scooter's learned low-battery power limit (nil = not learned: no change)
    public var lowBatteryPower: LBPLearned?

    public init() {}

    /// Within this distance of the route's end the rider has arrived
    public static let arrivedWithinM = 40.0

    /// M2-06: the route this ride follows (Where to?), or nil. Set before the ride starts or while it runs.
    public mutating func follow(_ route: RouteFollower?, utcOffsetMin: Int = 0) {
        etaMarks = []
        follower = route
        self.utcOffsetMin = utcOffsetMin
        arrivalDisplay = ArrivalDisplay()
    }

    public var isFollowing: Bool { follower != nil }
    /// The path being followed
    public var followedPath: [GeoPoint]? { follower?.path }

    private static func active(_ p: RidePhase) -> Bool { p == .starting || p == .riding }

    public mutating func update(_ input: LiveInput, at t: Double) -> LiveScreenState {
        let mode: LiveMode = input.phase == .riding ? .riding : (input.phase == .starting ? .starting : .ready)
        let active = Self.active(input.phase)
        if active && !Self.active(lastPhase) {
            banners.beginRide(messages: [])
            builder.reset()
        } else if !active && Self.active(lastPhase) {
            strip.rideEnded()
            stripHeat = HeatWatch()
            stripDarkDone = false
            banners = BannerQueue()
            builder.reset()
            follower = nil
        }
        lastPhase = input.phase

        let tiles = builder.update(input)
        var step: RouteFollower.Step?
        if input.phase == .riding, var f = follower {
            let pos = (input.lat != nil && input.lon != nil) ? GeoPoint(lat: input.lat!, lon: input.lon!) : nil
            let fresh = input.secondsWithoutGps == 0
            step = f.update(position: pos, gpsFresh: fresh, rideDistanceM: input.rideDistanceM, elapsedS: input.rideElapsedS ?? 0,
                            wheelLive: input.scooterLinked)
            follower = f
        }
        var shown: BannerQueue.Shown?
        if active {
            LiveAlerts.feed(&banners, input: input, chips: tiles.chips, at: t)
            shown = banners.tick(at: t, speedKmh: Double(tiles.speedKmh ?? 0))
        }

        var chips = tiles.chips
        if !active {
            chips = chips.filter { $0 == .offlineMap }
        } else if shown?.banner == .noGps {
            chips = chips.filter { $0 != .noGps }
        }
        let text: String? = shown.map { (s: BannerQueue.Shown) -> String in
            if s.banner == .noGps && input.locationDenied { return "No GPS \u{00B7} location is off for CorckieApp" }     // M6-06: permission revoked
            return (s.banner == .disconnected && input.formatChanged) ? "Scooter data format changed" : s.banner.text
        }
        var arrival: ArrivalStrip?
        var dotOverride: LivePath.Coord?
        var progress: RouteLiveProgress?
        var arrived = false
        var remaining: Double?
        // N13-6: arrival numbers only from a known place: on the route once GPS found the rider there and the wheel km agree
        // (without GPS the wheel carries the place on, so with the scooter gone too there is none), off the route only while GPS is there (the straight line to the end needs it)
        let gpsSilent = input.secondsWithoutGps > LiveFailsafe.gpsSilentMaxS
        let placeKnown = step.map { $0.offPath ? !gpsSilent : ($0.located && $0.trusted && (!gpsSilent || input.scooterLinked)) } ?? false
        if let step = step, let f = follower, placeKnown {
            let slower = LowBatteryPower.timeFactor(batteryPct: input.scooterBatteryPct.map { Int($0.rounded()) }, learned: lowBatteryPower)
            let shown = arrivalDisplay.show(remainingS: step.remainingS * slower, nowS: t)
            remaining = step.remainingS * slower
            arrival = ArrivalStrip(text: ArrivalStrip.text(destination: f.destinationName, arrivalS: shown, nowS: t, utcOffsetMin: utcOffsetMin),
                                   offRoute: step.offPath, deadReckoned: step.deadReckoned,
                                   short: ArrivalStrip.shortText(arrivalS: shown, nowS: t, utcOffsetMin: utcOffsetMin))
            // N13-5: no place on the route before GPS has found one (23 Dec: 14 km "at the start" gave a wrong arrival battery)
            if !step.offPath {
                progress = RouteLiveProgress(name: f.destinationName, routeKm: f.totalM / 1000, alongKm: step.alongM / 1000)
                arrived = (step.fixAlongM ?? -.infinity) >= f.totalM - Self.arrivedWithinM     // N13-6: a real fix, not the wheel
            }
            if step.deadReckoned, let d = step.dot { dotOverride = LivePath.Coord(lat: d.lat, lon: d.lon) }
            if !step.offPath {
                let done = f.totalM > 0 ? step.alongM / f.totalM * 100 : 0
                for p in EtaMark.percents where done >= Double(p) && !etaMarks.contains(where: { $0.percent == p }) {
                    etaMarks.append(EtaMark(percent: p, arrivalS: shown, atS: t))
                }
            }
        }
        var state = LiveScreenState(mode: mode, tiles: tiles, banner: shown, bannerText: text,
                               chips: chips, showClock: active, clockText: LiveScreenLogic.clock(input.rideElapsedS),
                               canClose: mode == .ready, showHoldToEnd: active, showNotRiding: mode == .starting,
                               dashedPath: active && input.phoneMode,
                               dotGreyed: tiles.chips.contains(.noGps))
        state.arrival = arrival
        state.dotOverride = dotOverride
        state.routeProgress = progress
        state.arrived = arrived
        state.remainingS = remaining
        state.dotHollow = dotOverride != nil
        if dotOverride != nil { state.dotGreyed = false }
        // N8-1 / N8-3: the warning-light strip (riding only; the conditions the app knows today)
        if active {
            var on: Set<WarningLight> = []
            if let temp = input.scooterTempC {
                stripHeat.update(temp)
                if stripHeat.level == .veryHot { on.insert(.motorVeryHot) } else if stripHeat.level == .hot { on.insert(.motorHot) }
            }
            if input.phoneMode { on.insert(.disconnected) }
            if input.phoneGpsOff { on.insert(.phoneBatteryLow) }
            if tiles.chips.contains(.noGps) && !input.phoneGpsOff { on.insert(.noGps) }
            if tiles.chips.contains(.offlineMap) { on.insert(.offlineMap) }
            if input.formatChanged { on.insert(.recordingProblem) }
            if input.rainSoon { on.insert(.rainSoon) }
            if input.powerCutLight { on.insert(.powerCut) }
            if input.brakeFaultLight { on.insert(.brakeFault) }
            // gear reminder: wheel speed within 1 km/h of the gear's cap for 60 s and a higher gear exists; gone on a gear change
            if let g = input.scooterGear, let cap = input.scooterCapKmh, let v = input.scooterSpeedKmh,
               g < WarningStrip.topGear, cap > 0, abs(v - Double(cap)) <= 1 {
                if gearAtCapSince == nil { gearAtCapSince = t }
                if let s = gearAtCapSince, t - s >= WarningStrip.gearHoldS { on.insert(.gearReminder) }
            } else {
                gearAtCapSince = nil
            }
            if tiles.speedSource == .gps && !input.phoneMode { on.insert(.phoneTookOver) }
            if let below = lowBatteryPower?.belowPct, let pct = input.smoothedBatteryPct ?? input.scooterBatteryPct,
               pct > Double(below), pct <= Double(below + WarningStrip.powerLimitAheadPct) {
                on.insert(.powerLimitSoon)
            }
            // dark before you arrive: once per ride, clears when it is dark or the ride ends
            // N13-6: silent without GPS, and on a followed route without a known place
            if !stripDarkDone, !gpsSilent, follower == nil || placeKnown, let lat = input.lat, let lon = input.lon {
                if SunPosition.isDark(lat: lat, lon: lon, epochS: t) {
                    stripDarkDone = true
                } else if SunPosition.darkBeforeArrival(lat: lat, lon: lon, nowS: t, remainingS: remaining) {
                    on.insert(.darkBeforeArrival)
                }
            }
            state.warningTones = strip.update(on: on, wheelSpeedKmh: input.scooterSpeedKmh, at: t)
            state.warnings = strip.shown
            state.warningsExpandable = strip.canExpand(at: t)
            state.warningsNeverShown = strip.neverShown
        }
        return state
    }

    /// The rider taps a banner away. Refused (false) at 5 km/h or more.
    @discardableResult
    public mutating func tapBanner(speedKmh: Double) -> Bool {
        banners.dismissCurrent(speedKmh: speedKmh)
    }
}

/// The stop button: a tap does nothing, only a hold of T19 (1 s) ends the ride.
public struct HoldToEnd: Equatable, Sendable {
    public private(set) var startedAt: Double?
    public let holdS: Double

    public init(holdS: Double = T.t19EndHoldS) { self.holdS = holdS }

    public mutating func begin(at t: Double) { startedAt = t }
    public mutating func cancel() { startedAt = nil }

    /// 0...1 for the ring around the button
    public func progress(at t: Double) -> Double {
        guard let s = startedAt else { return 0 }
        return min(1, max(0, (t - s) / holdS))
    }

    public func completed(at t: Double) -> Bool {
        guard let s = startedAt else { return false }
        return t - s >= holdS
    }
}

/// The ride's path so far, in runs of one speed colour and one line style (solid, or dashed in phone mode).
public struct LivePath: Equatable, Sendable {
    public struct Coord: Equatable, Sendable {
        public var lat: Double
        public var lon: Double

        public init(lat: Double, lon: Double) {
            self.lat = lat
            self.lon = lon
        }
    }

    public struct Segment: Equatable, Sendable {
        /// 0 (slowest) ... `bucketCount - 1`
        public var bucket: Int
        public var dashed: Bool
        public var coords: [Coord]
    }

    public static let bucketCount = 5
    /// A new point must be this far from the last one
    public static let minStepM = 3.0
    public private(set) var segments: [Segment] = []
    private var last: Coord?

    public init() {}

    public static func bucket(speedKmh: Double) -> Int {
        switch speedKmh {
        case ..<10: return 0
        case ..<20: return 1
        case ..<30: return 2
        case ..<40: return 3
        default: return 4
        }
    }

    public var pointCount: Int { segments.reduce(0) { $0 + $1.coords.count } }

    public mutating func reset() {
        segments = []
        last = nil
    }

    public mutating func add(lat: Double, lon: Double, speedKmh: Double, dashed: Bool) {
        let c = Coord(lat: lat, lon: lon)
        if let l = last, Self.metres(l, c) < Self.minStepM { return }
        let b = Self.bucket(speedKmh: speedKmh)
        if var s = segments.last, s.bucket == b, s.dashed == dashed {
            s.coords.append(c)
            segments[segments.count - 1] = s
        } else {
            // the new run starts where the old one ended, so the line has no hole
            segments.append(Segment(bucket: b, dashed: dashed, coords: (last.map { [$0] } ?? []) + [c]))
        }
        last = c
    }

    static func metres(_ a: Coord, _ b: Coord) -> Double {
        let dLat = (b.lat - a.lat) * 111_320
        let dLon = (b.lon - a.lon) * 111_320 * cos(a.lat * .pi / 180)
        return (dLat * dLat + dLon * dLon).squareRoot()
    }
}
