import CorckieSim
@testable import CorckieCore
import XCTest

/// Batch 12, first install: money that adds up (N12-8), trips that don't swallow a day (N12-9), Road wet / dry (N12-10), days left
/// (N12-11). Made-up places, rides and prices only.
final class Batch112Tests: XCTestCase {
    private let day: Int64 = 86_400_000
    private let t0: Int64 = 1_790_000_000_000

    // MARK: N12-8 money

    private let prices = StatsPrices(packWh: 1260, fuelLPer100km: 7, fuelHistory: PriceHistory([PricePoint(validFrom: "2026-01-01", value: 7.13)]),
                                     electricityHistory: PriceHistory([PricePoint(validFrom: "2000-01-01", value: 0.64)]))

    private func ride(_ d: Int, km: Double, kind: String = "ride", used: Double? = 10) -> StatsRide {
        StatsRide(startAt: t0 + Int64(d) * day, utcOffsetMin: 120, kind: kind, distanceM: km * 1000, totalS: km * 120, usedPct: used)
    }

    private func base(kmBefore: Double = 0) -> OverallStats {
        OverallCalc.compute(OverallInput(purchaseDay: "2026-09-02", latestOdometerKm: nil, odometerAtFirstRideKm: kmBefore, rides: [], whPerPct: 12.6,
                                         fuel: prices.fuelHistory!, electricity: prices.electricityHistory!, todayDay: "2026-12-12"))
    }

    func test_N12_8_everyPeriod_savedOverKmIsPerKm() throws {
        let rides = (0..<120).map { ride($0, km: 1.3 + Double($0 % 13) * 1.7, kind: $0 % 9 == 0 ? "shortHop" : "ride", used: Double($0 % 12)) }
        for span in StatsSpan.allCases {
            for mode in [StatsMode.calendar, .rolling] {
                let p = StatsCalc.period(span: span, mode: mode, nowMs: t0 + 100 * day, utcOffsetMin: 120)
                let t = StatsCalc.totals(rides, period: p, prices: prices, utcOffsetMin: 120)
                let net = max(0, try XCTUnwrap(t.fuelSavedIls))
                let shown = InfoFormula.shownSaved(gross: net + t.electricityIls, electricity: t.electricityIls)
                let km = InfoFormula.round(t.km, InfoFormula.kmDecimals(t.km))
                let perKm = try XCTUnwrap(InfoFormula.periodPerKm(savedIls: shown, km: t.km))
                XCTAssertEqual(perKm, InfoFormula.round(shown / km), accuracy: 1e-9, "\(span) \(mode)")
            }
        }
        XCTAssertNil(InfoFormula.periodPerKm(savedIls: 0, km: 0))
    }

    func test_N12_8_lifetime_oneBasis_addsUp() throws {
        let rides = [ride(0, km: 14), ride(1, km: 1.5), ride(2, km: 9, kind: "shortHop"), ride(3, km: 20, used: nil), ride(4, km: 30, used: 22)]
        let s = OverallCalc.onOneBasis(base(kmBefore: 692.1), rides: rides, prices: prices)
        XCTAssertEqual(s.kmWithApp, 65.5, accuracy: 1e-9, "real rides, like the periods' Distance")
        XCTAssertEqual(s.totalKm, 692.1 + 65.5, accuracy: 1e-9)
        let perKm = try XCTUnwrap(InfoFormula.shownPerKm(s))
        XCTAssertEqual(perKm, InfoFormula.round(s.shownSavedIls / InfoFormula.round(s.totalKm, 0)), accuracy: 1e-9)
        XCTAssertTrue(InfoFormula.overall(s).partsSumToTotal)
        XCTAssertTrue(InfoFormula.perKm(s).partsSumToTotal)
        XCTAssertEqual(InfoFormula.overall(s).formula.last?.value ?? 0, s.shownSavedIls, accuracy: 1e-9, "the sheet and the tile say the same")
        XCTAssertEqual(s.carLitres, (692.1 + 64) * 0.07, accuracy: 1e-6, "the petrol of the km that saved money")
        XCTAssertEqual(s.netSavedIls, SavingsRule.total(rides, prices: prices).savedIls + base(kmBefore: 692.1).preAppNetIls, accuracy: 1e-9)
    }

    func test_N12_8_oneScooter_neverMixesAnothers() {
        let a = [ride(0, km: 14), ride(1, km: 22)], b = [ride(2, km: 31), ride(3, km: 8)]
        let onA = OverallCalc.onOneBasis(base(), rides: a, prices: prices), onB = OverallCalc.onOneBasis(base(), rides: b, prices: prices)
        let all = OverallCalc.onOneBasis(base(), rides: a + b, prices: prices)
        XCTAssertEqual(onA.totalKm, 36, accuracy: 1e-9)
        XCTAssertEqual(onA.totalKm + onB.totalKm, all.totalKm, accuracy: 1e-9)
        XCTAssertEqual(onA.netSavedIls + onB.netSavedIls, all.netSavedIls, accuracy: 1e-9)
        XCTAssertEqual(onA.carLitres + onB.carLitres, all.carLitres, accuracy: 1e-9)
    }

    // MARK: N12-9 arrival

    private func at(_ x: Double, _ y: Double) -> GeoPoint {
        let c = SyntheticRoutes.coordinate((x: x, y: y))
        return GeoPoint(lat: c.lat, lon: c.lon)
    }

    private func sample(_ t: Double, _ x: Double, _ y: Double, acc: Double = 5) -> RoutePathSample {
        let p = at(x, y)
        return RoutePathSample(lat: p.lat, lon: p.lon, hAccM: acc, odometerKm: 100 + t * 0.007, t: t)
    }

    /// B116: the last fix at the door is too rough to use, and the last good one is just outside a 25 m circle
    func test_N12_9_aGoodFixInTheLastMinuteInsideTheCircle_isAnArrival() {
        let home = PlaceInfo(id: "home", name: "Home", point: at(0, 0), radiusM: 25)
        let tail = [sample(480, 300, 0), sample(545, 20, 0), sample(555, 28, 0), sample(560, 2, 0, acc: 40)]
        let s = TripBuilder.shape(tail)
        XCTAssertEqual(s.lastFixes.count, 2, "the last 60 s, good fixes only")
        let ride = RoutedRide(id: "r", startAt: 0, distanceM: 5_000, shape: s)
        let book = RouteBook(places: [home])
        XCTAssertEqual(book.endPlaces(of: ride).end?.id, "home")
        // without times (older callers) the arrival zone still reaches it
        XCTAssertEqual(PlaceMatcher.arrival(last: at(28, 0), lastFixes: [], in: [home], tripLengthM: 5_000)?.id, "home")
    }

    func test_N12_9_arrivalZone_is3xTheRadius_between50And150m() {
        func zone(_ r: Double?) -> Double? { PlaceMatcher.arrivalZoneM(of: PlaceInfo(id: "p", point: at(0, 0), radiusM: r)) }
        XCTAssertEqual(zone(25), 75)
        XCTAssertEqual(zone(10), 50)
        XCTAssertEqual(zone(100), 150)
        XCTAssertEqual(zone(400), 400, "never smaller than the place's own circle")
        XCTAssertNil(zone(nil), "an automatic circle is 100 m or more already")
        let outlined = PlaceInfo(id: "p", point: at(0, 0), radiusM: 25, outline: [at(-10, -10), at(10, -10), at(0, 10)])
        XCTAssertNil(PlaceMatcher.arrivalZoneM(of: outlined), "a drawn outline says exactly where the place is")
    }

    func test_N12_9_garageEnd60m_arrives_farEndDoesNot_andTheNearestOfTwoPlacesWins() {
        let home = PlaceInfo(id: "home", point: at(0, 0), radiusM: 25), shop = PlaceInfo(id: "shop", point: at(100, 0), radiusM: 25)
        XCTAssertEqual(PlaceMatcher.arrival(last: at(0, 60), lastFixes: [], in: [home], tripLengthM: 5_000)?.id, "home")
        XCTAssertNil(PlaceMatcher.arrival(last: at(0, 90), lastFixes: [], in: [home], tripLengthM: 5_000))
        XCTAssertEqual(PlaceMatcher.arrival(last: at(40, 0), lastFixes: [], in: [shop, home], tripLengthM: 5_000)?.id, "home")
        XCTAssertEqual(PlaceMatcher.arrival(last: at(60, 0), lastFixes: [], in: [shop, home], tripLengthM: 5_000)?.id, "shop")
    }

    func test_N12_9_ridingPastAPlace_isNoArrival() {
        let home = PlaceInfo(id: "home", point: at(0, 0), radiusM: 25)
        XCTAssertNil(PlaceMatcher.arrival(last: at(400, 0), lastFixes: [at(0, 0), at(200, 0), at(400, 0)], in: [home], tripLengthM: 5_000))
    }

    /// The route to a place is matched too when the ride ends in its arrival zone, not only in its circle
    func test_N12_9_theRouteIsFoundFromTheArrivalZone() {
        let uni = PlaceInfo(id: "uni", point: at(0, 4_000), radiusM: 25), home = PlaceInfo(id: "home", point: at(0, 0), radiusM: 25)
        let book = RouteBook(places: [uni, home], routes: [RouteInfo(id: "R", fromPlaceId: "uni", toPlaceId: "home", usualDistanceM: 4_000, state: .saved, sizeClass: "ride")])
        XCTAssertNil(book.matchRoute(start: at(0, 4_000), end: at(0, 60), distanceM: 4_000))
        XCTAssertEqual(book.matchRoute(start: at(0, 4_000), end: at(0, 60), distanceM: 4_000, arrivedId: "home")?.id, "R")
    }

    // MARK: N12-9 trips

    private func leg(_ id: String, end: String? = nil, startS: Double, endS: Double, startPct: Double?, endPct: Double?) -> TripRules.Leg {
        TripRules.Leg(rideId: id, destinationPlaceId: "home", destinationName: "Home", endPlaceId: end, startLat: 10, startLon: 20, endLat: 10, endLon: 20,
                      dayKey: "2026-10-24", startAtMs: Int64(startS * 1000), endAtMs: Int64(endS * 1000), startPct: startPct, endPct: endPct)
    }

    /// B117: a short ride, 6 h parked and charged, then another ride: two trips
    func test_N12_9_aLongStopOrACharge_endsTheTrip() {
        let open = TripRules.afterRide(leg("a", startS: 0, endS: 1_020, startPct: 70, endPct: 57), open: nil).open
        XCTAssertNotNil(open)
        let later = TripRules.afterRide(leg("b", end: "home", startS: 23_100, endS: 23_880, startPct: 97, endPct: 88), open: open)
        XCTAssertNil(later.merge, "6 h and a charge between them")
        let charged = TripRules.afterRide(leg("b", end: "home", startS: 2_000, endS: 2_900, startPct: 70, endPct: 66), open: open)
        XCTAssertNil(charged.merge, "a short stop, but it was charged")
        let coffee = TripRules.afterRide(leg("b", end: "home", startS: 3_000, endS: 3_900, startPct: 58, endPct: 52), open: open)
        XCTAssertEqual(coffee.merge, ["a", "b"], "33 min and the battery's own small recovery: one trip")
        let limit = TripRules.afterRide(leg("b", end: "home", startS: 1_020 + 45 * 60 + 1, endS: 9_000, startPct: 57, endPct: 52), open: open)
        XCTAssertNil(limit.merge, "over 45 min")
        // a leg that does not arrive opens its own trip
        XCTAssertEqual(TripRules.afterRide(leg("c", startS: 23_100, endS: 23_880, startPct: 97, endPct: 88), open: open).open?.legIds, ["c"])
    }

    func test_N12_9_aTripStoredByAnOlderVersion_stillReads() throws {
        let old = #"{"placeId":"home","placeName":"Home","legIds":["a"],"endLat":10,"endLon":20,"dayKey":"2026-10-24"}"#
        let trip = try JSONDecoder().decode(TripRules.OpenTrip.self, from: Data(old.utf8))
        XCTAssertNil(trip.endAtMs)
        XCTAssertEqual(TripRules.afterRide(leg("b", end: "home", startS: 23_100, endS: 23_880, startPct: 97, endPct: 88), open: trip).merge, ["a", "b"],
                       "unknown times: joined as before")
    }

    func test_N12_9_splitLine_onlyForLongStops() {
        XCTAssertNil(TripRules.splitLine(stopS: 45 * 60))
        XCTAssertTrue(TripRules.splitLine(stopS: 22_080)?.contains("Split into two rides?") ?? false)
    }

    // MARK: N12-10 road

    func test_N12_10_roadState_defaultsToDry_rainIsWet_theRiderWins() {
        XCTAssertEqual(RoadState(override: nil, weather: nil).line, "No rain recorded")
        XCTAssertFalse(RoadState(override: nil, weather: nil).isWet)
        XCTAssertFalse(RoadState(override: nil, weather: "dry").isWet)
        XCTAssertEqual(RoadState(override: nil, weather: "light").title, "Wet")
        XCTAssertEqual(RoadState(override: nil, weather: "heavy").line, "Rain recorded")
        XCTAssertFalse(RoadState(override: "dry", weather: "light").isWet)
        XCTAssertEqual(RoadState(override: "wet", weather: "dry").line, "Changed by you")
    }

    private func energy(_ i: Int, _ whKm: Double, wet: Bool = false) -> EnergyRide {
        EnergyRide(rideId: "r\(i)", day: 100 + i, routeId: "R", distanceKm: 6, energyWh: whKm * 6 * (1 + [0, 0.02, -0.02, 0.01][i % 4]), airTempC: 20,
                   headwindKmh: 5, wet: wet, avgKmh: 18, stopsPerKm: 1, mainGear: 3, gapS: 0, wheelOverGps: 1, pull: 100, motorRiseC: 15, firmware: "1")
    }

    func test_N12_10_tyreHint_leavesWetRidesOut_alsoAfterwards() {
        var book = EnergyBook()
        for i in 0..<15 { _ = EnergyHint.ride(&book, scooterId: "s", energy(i, 20), packWh: 500) }
        let normal = book
        XCTAssertEqual(EnergyHint.ride(&book, scooterId: "s", energy(15, 30, wet: true), packWh: 500).skipped, .wet)
        XCTAssertEqual(book.scooters["s"]?.ratios, normal.scooters["s"]?.ratios)
        // two high rides light the hint; the rider says the second was on a wet road
        _ = EnergyHint.ride(&book, scooterId: "s", energy(16, 30), packWh: 500)
        XCTAssertNotEqual(EnergyHint.ride(&book, scooterId: "s", energy(17, 30), packWh: 500).stepAfter, .quiet)
        XCTAssertTrue(EnergyHint.leaveOut(&book, rideId: "r17"))
        XCTAssertEqual(book.scooters["s"]?.step, .quiet)
        XCTAssertFalse(EnergyHint.leaveOut(&book, rideId: "never"))
    }

    // MARK: N12-11 days left

    func test_N12_11_wholeDaysRoundedDown() {
        func left(_ ms: Int64) -> AppExpiry.DaysLeft { AppExpiry.daysLeft(expiryMs: t0 + ms, nowMs: t0) }
        XCTAssertEqual(left(7 * day).text, "7 days left")
        XCTAssertEqual(left(6 * day - 1).text, "5 days left")
        XCTAssertEqual(left(3 * day).level, .calm)
        XCTAssertEqual(left(3 * day - 1), .init(level: .soon, text: "2 days left"))
        XCTAssertEqual(left(day), .init(level: .soon, text: "1 day left"))
        XCTAssertEqual(left(day - 1), .init(level: .last, text: "Last day"))
        XCTAssertEqual(left(0).level, .passed)
    }

    func test_N12_11_theLaterOfTheProfileAndTheTapWins_andOnlyDirectInstalls() {
        XCTAssertEqual(AppExpiry.expiry(profileMs: t0, refreshedAtMs: nil), t0)
        XCTAssertEqual(AppExpiry.expiry(profileMs: t0, refreshedAtMs: t0 - day), t0 + 6 * day)
        XCTAssertEqual(AppExpiry.expiry(profileMs: t0, refreshedAtMs: t0 - 9 * day), t0)
        XCTAssertTrue(AppExpiry.isDirectInstall(provisionedDevices: 1))
        XCTAssertFalse(AppExpiry.isDirectInstall(provisionedDevices: 0), "TestFlight and App Store")
    }

    func test_N12_11_theDateIsThePhonesDay() {
        // Thu 17 Dec 2026, 23:30 UTC = Fri 18 Dec in Israel
        let ms: Int64 = 1_797_550_200_000
        XCTAssertEqual(AppExpiry.stopsLine(expiryMs: ms, nowMs: t0, utcOffsetMin: 0), "CorckieApp stops working on Thu 17 Dec.")
        XCTAssertEqual(AppExpiry.stopsLine(expiryMs: ms, nowMs: t0, utcOffsetMin: 120), "CorckieApp stops working on Fri 18 Dec.")
    }
}
