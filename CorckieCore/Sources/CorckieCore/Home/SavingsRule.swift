import Foundation

/// Hotfix .14 (B114, owner 27 Nov): ONE rule for the money a ride saved, used by the Stats periods (`StatsCalc.totals` follows the
/// same M35b rule) and the lifetime numbers, so a period can never show more saved than the lifetime.
/// A ride saves when it is a real ride (not a short hop) over 2 km: the same km by car at the fuel price of its day, minus what the
/// ride cost in electricity at that day's rate. Money saved belongs to the rider: every real ride counts, whichever scooter it was on.
public enum SavingsRule {
    public static let minKm = 2.0

    /// One ride's net saving in ILS; 0 for a short hop or a ride of 2 km or less; nil without any fuel price
    public static func net(_ r: StatsRide, prices: StatsPrices) -> Double? {
        let km = r.distanceM / 1000
        guard r.kind == "ride", km > minKm else { return 0 }
        let dayKey = RideListLogic.dayKey(RideListLogic.localDay(startAt: r.startAt, utcOffsetMin: r.utcOffsetMin))
        guard let price = prices.fuelHistory?.value(on: dayKey)
                ?? StatsCalc.fuelPrice(forStart: r.startAt, offsetMin: r.utcOffsetMin, prices: prices) else { return nil }
        let rate = prices.electricityHistory?.value(on: dayKey) ?? prices.electricityIlsPerKwh
        return km * prices.fuelLPer100km / 100 * price - (r.usedPct ?? 0) * (prices.packWh / 100 / 1000) * rate
    }

    public struct Total: Equatable, Sendable {
        public var savedIls: Double
        /// N12-8: km of the real rides, the same Distance the Stats periods show (short hops are not in it)
        public var km: Double
        public var priced: Bool
        /// N12-8: petrol the car would have burnt on the rides that save (L)
        public var litres: Double = 0
        /// N12-8: what charging cost, and the kWh used, for every ride (the periods' Electricity)
        public var electricityIls: Double = 0
        public var kWh: Double = 0
    }

    public static func total(_ rides: [StatsRide], prices: StatsPrices) -> Total {
        var t = Total(savedIls: 0, km: 0, priced: false)
        for r in rides {
            if r.kind == "ride" { t.km += max(0, r.distanceM / 1000) }
            t.electricityIls += StatsCalc.rideCostIls(r, prices: prices)
            t.kWh += (r.usedPct ?? 0) * prices.packWh / 100 / 1000
            if r.kind == "ride", r.distanceM / 1000 > minKm { t.litres += r.distanceM / 1000 * prices.fuelLPer100km / 100 }
            if let n = net(r, prices: prices) {
                t.savedIls += n
                if r.kind == "ride", r.distanceM / 1000 > minKm { t.priced = true }
            }
        }
        return t
    }
}
