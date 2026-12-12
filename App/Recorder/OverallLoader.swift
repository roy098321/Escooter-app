import CorckieCore
import Foundation

// F-01: builds the Overall numbers from the stored rides, the price history and the purchase settings (Core `OverallCalc`, unit tested).
// Compiled into AppTests (database only, no UI types).

enum OverallSettings {
    static let purchaseDayKey = "overall.purchaseDay"
    static let purchaseOdoKey = "overall.purchaseOdoKm"
    /// Owner, 13 Oct: bought on 2 Sep 2026
    static let defaultPurchaseDay = "2026-09-02"

    static func purchaseDay(_ db: AppDatabase?) -> String { SettingsValue.text(db, purchaseDayKey) ?? defaultPurchaseDay }
    static func odometerAtPurchase(_ db: AppDatabase?) -> Double { SettingsValue.number(db, purchaseOdoKey) ?? 0 }
}

enum OverallLoader {
    static func history(_ rows: [PriceRow]) -> PriceHistory {
        PriceHistory(rows.map { PricePoint(validFrom: $0.validFrom, value: $0.value, unverified: $0.unverified) })
    }

    static func fuelHistory(_ db: AppDatabase) -> PriceHistory { history((try? PriceHistoryQueries(db).rows(kind: PriceHistoryQueries.fuel)) ?? []) }

    static func electricityHistory(_ db: AppDatabase) -> PriceHistory {
        let h = history((try? PriceHistoryQueries(db).rows(kind: PriceHistoryQueries.electricity)) ?? [])
        if !h.isEmpty { return h }
        // no history yet: the single rate that was set (or the default) has always applied
        let rate = StatsQueries(db).number(StatsQueries.electricityKey) ?? StatsPrices.defaultElectricityIlsPerKwh
        return PriceHistory([PricePoint(validFrom: "2000-01-01", value: rate)])
    }

    static func localDay(_ ms: Int64, offsetMin: Int) -> String { RideListLogic.dayKey(RideListLogic.localDay(startAt: ms, utcOffsetMin: offsetMin)) }

    /// What the pre-app estimate needs. `scooterId` (the Stats filter) on another scooter than the rider's first one: no estimate.
    static func input(_ db: AppDatabase, nowMs: Int64, utcOffsetMin: Int, scooterId: String? = nil) -> OverallInput {
        let q = StatsQueries(db)
        var data = try? q.overallRows()
        if let scooterId, data?.scooterId != scooterId { data = nil }
        let rides = (data?.rides ?? []).map { OverallRide(day: localDay($0.startAt, offsetMin: $0.offsetMin), km: $0.km, usedPct: $0.usedPct) }
        return OverallInput(purchaseDay: OverallSettings.purchaseDay(db), odometerAtPurchaseKm: OverallSettings.odometerAtPurchase(db),
                            latestOdometerKm: nil, odometerAtFirstRideKm: data?.firstOdoKm, rides: rides,
                            carLPer100km: q.number(StatsQueries.fuelUseKey) ?? StatsPrices.defaultFuelLPer100km,
                            whPerPct: CalibrationUpdater.current(db).whPerPct, fuel: fuelHistory(db), electricity: electricityHistory(db),
                            todayDay: localDay(nowMs, offsetMin: utcOffsetMin))
    }

    static func load(_ db: AppDatabase, nowMs: Int64 = FactorUpdater.nowMs(), utcOffsetMin: Int = RouteCardLoader.currentOffsetMin(),
                     scooterId: String? = nil) -> OverallStats {
        let s = OverallCalc.compute(input(db, nowMs: nowMs, utcOffsetMin: utcOffsetMin, scooterId: scooterId))
        // B114 + N12-8: distance, money, petrol and CO\u{2082} all from the same rides, by the same rule as the Stats periods
        let rides = (try? StatsQueries(db).rides(from: 0, to: nowMs + 86_400_000, scooterId: scooterId)) ?? []
        var out = OverallCalc.onOneBasis(s, rides: rides, prices: StatsLoader.prices(db))
        let garage = GarageService.registry(db)
        if garage.scooters.count >= 2 { out.scopeLabel = scooterId.flatMap { garage.scooter($0)?.displayName } ?? InfoFormula.allScooters }
        return out
    }

    /// ST5: the four headline tiles of the Overall section (km ridden, money saved, litres of fuel not burnt, CO2 not emitted)
    static func tiles(_ s: OverallStats) -> [(label: String, value: String)] {
        var out: [(label: String, value: String)] = [("Total distance", OverallCalc.km(s.totalKm))]
        if s.hasFuelPrice {
            out.append(("Saved", StatsCalc.money(s.shownSavedIls)))
        }
        out.append(("Fuel not burnt", OverallCalc.litres(s.carLitres)))
        out.append(("CO\u{2082} avoided", String(format: "%.0f kg", max(0, s.co2AvoidedKg))))
        return out
    }

}
