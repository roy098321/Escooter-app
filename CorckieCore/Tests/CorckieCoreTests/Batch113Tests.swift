import XCTest
@testable import CorckieCore

/// Batch 13 (113.271226.00): the destination picked in advance (N13-4), the sensor watch (N13-3), the ride report (N13-1)
final class Batch113Tests: XCTestCase {
    private let t0: Int64 = 1_790_000_000_000
    private let min: Int64 = 60_000

    // MARK: N13-4

    func testPickHoldsFor15Minutes() {
        let p = AdvancePick(key: "place:a", pickedAtMs: t0)
        XCTAssertEqual(p.minutesLeft(atMs: t0), 15)
        XCTAssertEqual(p.minutesLeft(atMs: t0 + 14 * min + 59_000), 1)
        XCTAssertTrue(p.holds(atMs: t0 + 14 * min + 59_000))
        XCTAssertFalse(p.holds(atMs: t0 + 15 * min + 1_000))
        XCTAssertNil(p.minutesLeft(atMs: t0 + 15 * min + 1_000))
        XCTAssertFalse(p.holds(atMs: t0 - 10 * min), "the phone clock was set back")
        XCTAssertEqual(AdvancePick.line(minutesLeft: 15), "Next ride \u{00B7} 15 min")
    }

    func testPickSurvivesARestartInThePocket() {
        var a = AdvancePickTracker()
        a.choose(key: "place:a", nowMs: t0)
        let saved = AdvancePick.parse(a.pick?.json)
        XCTAssertEqual(saved, a.pick)
        XCTAssertEqual(AdvancePickTracker(saved: saved, nowMs: t0 + 10 * min).pick?.key, "place:a")
        XCTAssertNil(AdvancePickTracker(saved: saved, nowMs: t0 + 16 * min).pick)
    }

    func testRideInTimeUsesItOnceAndLateRideDoesNot() {
        var t = AdvancePickTracker()
        t.choose(key: "r1", combination: true, nowMs: t0)
        t.tick(rideOn: true, riding: false, nowMs: t0 + 14 * min)
        t.tick(rideOn: true, riding: true, nowMs: t0 + 16 * min)       // recording began in time
        XCTAssertEqual(t.pick?.key, "r1")
        XCTAssertEqual(t.pick?.combination, true)
        t.tick(rideOn: true, riding: true, nowMs: t0 + 60 * min)
        XCTAssertEqual(t.pick?.key, "r1", "no time limit during the ride")
        t.tick(rideOn: false, riding: false, nowMs: t0 + 61 * min)
        XCTAssertNil(t.pick, "used once")

        var late = AdvancePickTracker()
        late.choose(key: "r1", nowMs: t0)
        late.tick(rideOn: true, riding: false, nowMs: t0 + 15 * min + 1_000)   // the app was asleep until the ride
        XCTAssertNil(late.pick)
    }

    func testWheelingTheScooterOutKeepsIt() {
        var t = AdvancePickTracker()
        t.choose(key: "place:a", nowMs: t0)
        t.tick(rideOn: true, riding: false, nowMs: t0 + 2 * min)
        t.tick(rideOn: false, riding: false, nowMs: t0 + 3 * min)      // dropped, never really riding
        XCTAssertEqual(t.pick?.key, "place:a")
        XCTAssertEqual(t.pick?.minutesLeft(atMs: t0 + 3 * min), 12)
        t.tick(rideOn: false, riding: false, nowMs: t0 + 16 * min)
        XCTAssertNil(t.pick)
    }

    func testPickedAgainStartsOverAndClears() {
        var t = AdvancePickTracker()
        t.choose(key: "a", nowMs: t0)
        t.choose(key: "b", nowMs: t0 + 10 * min)
        XCTAssertEqual(t.pick?.minutesLeft(atMs: t0 + 10 * min), 15)
        t.choose(key: nil, nowMs: t0 + 11 * min)
        XCTAssertNil(t.pick)
    }

    func testResumedRideKeepsItsDestination() {
        let used = AdvancePick(key: "a", pickedAtMs: t0, inRide: true)
        var back = AdvancePickTracker(saved: used, nowMs: t0 + 40 * min)
        back.tick(rideOn: false, riding: false, nowMs: t0 + 40 * min + 2_000)
        XCTAssertEqual(back.pick?.key, "a", "the ride has not been resumed yet")
        back.tick(rideOn: true, riding: true, nowMs: t0 + 40 * min + 4_000)
        XCTAssertEqual(back.pick?.key, "a")
        var gone = AdvancePickTracker(saved: used, nowMs: t0 + 40 * min)
        gone.tick(rideOn: false, riding: false, nowMs: t0 + 42 * min)
        XCTAssertNil(gone.pick, "no ride came back")
    }

    func testPickedDuringARideBelongsToThatRide() {
        var t = AdvancePickTracker()
        t.tick(rideOn: true, riding: true, nowMs: t0)
        t.choose(key: "a", nowMs: t0 + min)
        XCTAssertEqual(t.pick?.inRide, true)
        t.tick(rideOn: false, riding: false, nowMs: t0 + 5 * min)
        XCTAssertNil(t.pick)
    }

    // MARK: N13-3

    func testSensorWatchRestartsSilentSensors() {
        var w = SensorWatch()
        XCTAssertFalse(w.shouldRestart(rideOn: true, allowed: true, lastDataAt: nil, now: 100))
        XCTAssertFalse(w.shouldRestart(rideOn: true, allowed: true, lastDataAt: nil, now: 119))
        XCTAssertTrue(w.shouldRestart(rideOn: true, allowed: true, lastDataAt: nil, now: 120))
        XCTAssertFalse(w.shouldRestart(rideOn: true, allowed: true, lastDataAt: nil, now: 150), "one try a minute")
        XCTAssertTrue(w.shouldRestart(rideOn: true, allowed: true, lastDataAt: nil, now: 180))
        XCTAssertFalse(w.shouldRestart(rideOn: true, allowed: true, lastDataAt: 239, now: 241), "data came")
        XCTAssertFalse(w.shouldRestart(rideOn: true, allowed: false, lastDataAt: nil, now: 400), "location is off")
        XCTAssertFalse(w.shouldRestart(rideOn: false, allowed: true, lastDataAt: nil, now: 500))
        XCTAssertFalse(w.shouldRestart(rideOn: true, allowed: true, lastDataAt: 10, now: 501), "a new ride gets its 20 s")
    }

    // MARK: N13-5

    /// The 23 Dec ride: a followed route, wheel km counting, no GPS fix at all: no place on the route
    func testNoPlaceOnTheRouteBeforeGpsFoundOne() {
        let path = (0...100).map { GeoPoint(lat: 0.001 * Double($0), lon: 0) }
        guard var f = RouteFollower(destinationName: "Home", path: path, todayS: 1_800) else { return XCTFail("no route") }
        let blind = f.update(position: nil, gpsFresh: false, rideDistanceM: 5_000, elapsedS: 600)
        XCTAssertFalse(blind.located)
        XCTAssertTrue(f.update(position: path[50], gpsFresh: true, rideDistanceM: 5_500, elapsedS: 660).located)
        // a tunnel after that: the wheel carries the place on
        let tunnel = f.update(position: path[50], gpsFresh: false, rideDistanceM: 6_000, elapsedS: 700)
        XCTAssertTrue(tunnel.located)
        XCTAssertTrue(tunnel.deadReckoned)
    }

    /// Battery falling along a 14 km route: with GPS there is an arrival number, a minute after the last fix there is none
    func testNoArrivalBatteryWithoutGps() {
        func ride(silentS: Double) -> (said: [V09Message], arrival: Double?) {
            var d = V09Director()
            var said: [V09Message] = []
            for s in 0...900 {
                let km = Double(s) * 0.008
                var i = V09Input(t: Double(s), pct: 60 - km * 4, rideKm: km, speedKmh: 29, usualPctPerKm: 4, routeKm: 14, alongKm: 0,
                                 elapsedS: Double(s), remainingS: 1_500)
                i.levelPct = 60 - km * 4
                i.levelStartPct = 60
                i.tensReached = []
                i.gpsSilentS = silentS
                said += d.update(i)
            }
            return (said, d.numbers.arrivalPct)
        }
        func arrivalLines(_ m: [V09Message]) -> Int { m.filter { ["drop", "low"].contains($0.kind) }.count }
        let known = ride(silentS: 0), blind = ride(silentS: V09Director.gpsSilentMaxS + 1)
        XCTAssertNotNil(known.arrival)
        XCTAssertGreaterThan(arrivalLines(known.said), 0)
        XCTAssertNil(blind.arrival)
        XCTAssertEqual(arrivalLines(blind.said), 0)
        XCTAssertFalse(blind.said.contains(.turnBackSoon) || blind.said.contains(.turnBackNow))
    }

    // MARK: N13-2

    func testRidesWithoutABatteryReadingAreSaid() {
        let p = StatsPeriod(startMs: t0, endMs: t0 + 7 * 86_400_000, label: "", isPartial: false, dayCount: 7)
        func r(_ used: Double?) -> StatsRide {
            StatsRide(startAt: t0 + 1_000, utcOffsetMin: 0, kind: "ride", distanceM: 10_000, totalS: 900, usedPct: used)
        }
        let t = StatsCalc.totals([r(26), r(24), r(nil)], period: p, prices: StatsPrices(packWh: 1_200), utcOffsetMin: 0)
        XCTAssertEqual(t.charges, 0.5, accuracy: 0.0001)
        XCTAssertEqual(t.ridesWithoutBattery, 1)
        XCTAssertNil(StatsCalc.withoutBatteryNote(0))
        XCTAssertEqual(StatsCalc.withoutBatteryNote(2), "2 rides had no battery reading and are not counted.")
    }

    // MARK: N13-1

    private func ride(_ id: String, _ at: Int64, kind: String = "ride", status: String = "ended", end: String = "scooterOff",
                      scooter: String? = nil, gps: Bool? = true) -> ReportRide {
        ReportRide(id: id, startAt: at, endAt: at + 20 * min, kind: kind, status: status, endReason: end, scooterId: scooter, hasGps: gps,
                   ignoredReadings: 0, merged: false)
    }

    func testReportScoresTheRidesWorthLookingAt() {
        let h = 60 * min
        let rides = [ride("plain", t0), ride("nogps", t0 + 5 * h, gps: false), ride("lost", t0 + 10 * h, end: "disconnected"),
                     ride("restart", t0 + 15 * h), ride("asked", t0 + 20 * h), ride("hot", t0 + 25 * h), ride("out", t0 + 30 * h, kind: "discarded", gps: false)]
        let diary = [DiaryLine(atMs: t0 + 15 * h + 5 * min, kind: "app", text: "Launch 113 in the background"),
                     DiaryLine(atMs: t0 + 25 * h + 5 * min, kind: "voice", text: "Motor hot.")]
        let asked = (t0 + 20 * h + 40 * min)...(t0 + 20 * h + 45 * min)
        let top = RideReport.reasons(rides, diary: diary, ownerReports: [asked]).mapValues { $0[0] }
        XCTAssertEqual(top, ["plain": .newest, "nogps": .focus, "lost": .unusualEnd, "restart": .restart, "asked": .ownerReport, "hot": .warning,
                             "out": .leftOut])
        XCTAssertEqual(ReportReason.allCases.map(\.rawValue).max(), ReportReason.focus.rawValue, "the watch list wins")
    }

    func testFirstRidesOfAScooterAndTheNewestThree() {
        let rides = (0..<6).map { ride("r\($0)", t0 + Int64($0) * 60 * min, scooter: "s") }
        let why = RideReport.reasons(rides, diary: [], ownerReports: [])
        XCTAssertEqual(rides.filter { why[$0.id]!.contains(.newScooter) }.map(\.id), ["r0", "r1", "r2"])
        XCTAssertEqual(RideReport.alwaysIn(rides), ["r3", "r4", "r5"])
    }

    func testTooBigDropsTheLeastInterestingAndNeverTheKept() {
        typealias F = ExportCap.DetailFile
        let files = [F(name: "old-focus", atMs: 1, kind: .raw, bytes: 100, score: 100), F(name: "old-plain", atMs: 2, kind: .raw, bytes: 100),
                     F(name: "mid-plain", atMs: 3, kind: .raw, bytes: 100), F(name: "newest", atMs: 9, kind: .raw, bytes: 100, keep: true)]
        XCTAssertEqual(ExportCap.dropOrder(files).map(\.name), ["old-plain", "mid-plain", "old-focus"])
        XCTAssertFalse(ExportCap.toDrop(files, zipBytes: 9_000, rawBytes: 9_000, cap: 1).contains { $0.keep })
    }

    func testReportTextsAndCap() {
        XCTAssertEqual(RideReport.capBytes, 18 * 1_024 * 1_024)
        XCTAssertEqual(RideReport.disclaimer, "Includes your recent rides and places.")
        XCTAssertEqual(RideReport.daySummary(day: "2026-12-01", kinds: ["ride": 2, "app": 1]), "2026-12-01: 3 lines (app 1, ride 2)")
        XCTAssertFalse(RideReport.matters(DiaryLine(atMs: 1, kind: "bluetooth", text: "scan")))
    }

    /// The row is first in Settings and its line about places is always there
    func testTheReportIsFirstInSettings() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("App")
        let settings = try String(contentsOf: app.appendingPathComponent("UI/Settings/SettingsView.swift"), encoding: .utf8)
        let report = try XCTUnwrap(settings.range(of: "SendReportSection()"))
        let scooter = try XCTUnwrap(settings.range(of: "scooterSection "))
        XCTAssertLessThan(report.lowerBound, scooter.lowerBound)
        let row = try String(contentsOf: app.appendingPathComponent("UI/Settings/MissedRideViews.swift"), encoding: .utf8)
        XCTAssertTrue(row.contains("Text(RideReport.disclaimer)"))
    }
}
