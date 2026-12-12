import Foundation

/// M2-01: a named (or not yet named) spot. `radiusM == nil` = automatic (5% of the trip, T60).
public struct PlaceInfo: Codable, Equatable, Sendable {
    public var id: String
    public var name: String?
    public var point: GeoPoint
    public var radiusM: Double?
    public var canCharge: Bool
    /// Note 18: the drawn outline (≥ 3 points) that replaces the circle; nil = circle
    public var outline: [GeoPoint]?

    public init(id: String, name: String? = nil, point: GeoPoint, radiusM: Double? = nil, canCharge: Bool = false, outline: [GeoPoint]? = nil) {
        self.id = id
        self.name = name
        self.point = point
        self.radiusM = radiusM
        self.canCharge = canCharge
        self.outline = PlaceOutline.isValid(outline) ? outline : nil
    }
}

/// What the route logic needs of one ride's samples, in time order.
public struct RoutePathSample: Equatable, Sendable {
    public var lat: Double?
    public var lon: Double?
    public var hAccM: Double?
    public var odometerKm: Double?
    /// N12-9: seconds from the ride's start (nil = unknown: no "last 60 s")
    public var t: Double?

    public init(lat: Double?, lon: Double?, hAccM: Double?, odometerKm: Double?, t: Double? = nil) {
        self.t = t
        self.lat = lat
        self.lon = lon
        self.hAccM = hAccM
        self.odometerKm = odometerKm
    }
}

/// The geometry of one ride: where it started and ended (nil = no good GPS there) and its path every 10 m.
public struct TripShape: Equatable, Sendable {
    public var start: GeoPoint?
    public var end: GeoPoint?
    /// Good fixes, resampled every 10 m (M12 "Resample")
    public var path: [GeoPoint]
    /// Two good fixes were more than 150 m apart (GPS lost for a while): the straight line between them is a guess, so
    /// this ride never creates a new variant
    public var hasGap: Bool
    /// N12-9 (B116): the good fixes of the ride's last `TripBuilder.arrivalWindowS`, oldest first
    public var lastFixes: [GeoPoint]

    public init(start: GeoPoint?, end: GeoPoint?, path: [GeoPoint], hasGap: Bool = false, lastFixes: [GeoPoint] = []) {
        self.lastFixes = lastFixes
        self.start = start
        self.end = end
        self.path = path
        self.hasGap = hasGap
    }

    public static let empty = TripShape(start: nil, end: nil, path: [])
}

public enum TripBuilder {
    /// A good fix may be this far (by the wheel odometer) from the ride's start or end and still count as
    /// "the start" / "the end" (M11 S3 says ~100 m; the odometer moves in 0.1 km steps, so 150 m here).
    public static let endZoneM = 150.0
    public static let pathStepM = 10.0
    /// Fixes further apart than this are a GPS gap
    public static let gapM = 150.0
    /// N12-9 (B116): a good fix this close to the ride's end (s) inside a place's circle counts as arriving there
    public static let arrivalWindowS = 60.0

    /// M11: start = first good fix, end = last good fix, each only when the odometer says it is within
    /// `endZoneM` of the ride's first / last odometer reading; otherwise that end is unknown (nil).
    public static func shape(_ samples: [RoutePathSample]) -> TripShape {
        var fixes: [(point: GeoPoint, odo: Double?)] = []
        for s in samples {
            guard let lat = s.lat, let lon = s.lon else { continue }
            if let acc = s.hAccM, acc > T.t28GoodFixM { continue }
            if let last = fixes.last, last.point.lat == lat, last.point.lon == lon { continue }
            fixes.append((GeoPoint(lat: lat, lon: lon), s.odometerKm))
        }
        guard let first = fixes.first, let last = fixes.last else { return .empty }
        let odos = samples.compactMap { $0.odometerKm }
        var startKnown = true
        var endKnown = true
        if let o0 = odos.first, let o1 = odos.last, let f0 = first.odo, let f1 = last.odo {
            startKnown = (f0 - o0) * 1000 <= endZoneM
            endKnown = (o1 - f1) * 1000 <= endZoneM
        }
        let path = Geo.resample(fixes.map { $0.point }, stepM: pathStepM)
        var gap = false
        if fixes.count >= 2 {
            for i in 1..<fixes.count where Geo.distanceM(fixes[i - 1].point, fixes[i].point) > gapM { gap = true }
        }
        return TripShape(start: startKnown ? first.point : nil, end: endKnown ? last.point : nil, path: path, hasGap: gap,
                         lastFixes: lastFixes(samples))
    }

    static func lastFixes(_ samples: [RoutePathSample]) -> [GeoPoint] {
        guard let endT = samples.last?.t else { return [] }
        return samples.compactMap { s -> GeoPoint? in
            guard let t = s.t, endT - t <= arrivalWindowS, let lat = s.lat, let lon = s.lon else { return nil }
            if let acc = s.hAccM, acc > T.t28GoodFixM { return nil }
            return GeoPoint(lat: lat, lon: lon)
        }
    }
}

public enum PlaceMatcher {
    /// M11 / T60: 5% of the trip length, clamped to 100 m – 1 km.
    public static func toleranceM(tripLengthM: Double) -> Double {
        max(T.t60SamePlaceMinM, min(T.t60SamePlaceMaxM, tripLengthM * T.t60SamePlaceShare))
    }

    /// The radius a place uses for a trip of this length: its own override, else the automatic tolerance.
    public static func radiusM(of place: PlaceInfo, tripLengthM: Double) -> Double {
        place.radiusM ?? toleranceM(tripLengthM: tripLengthM)
    }

    /// The place reaches the point: inside its outline (note 18), else inside its circle for a trip of this length
    public static func reaches(_ place: PlaceInfo, _ point: GeoPoint, tripLengthM: Double) -> Bool {
        if let poly = place.outline { return PlaceOutline.contains(poly, point) }
        return Geo.distanceM(point, place.point) <= radiusM(of: place, tripLengthM: tripLengthM)
    }

    // MARK: N12-9 arrival (B116), for the app's records only; the spoken "ride over" keeps the place's own circle

    /// The quiet arrival zone: 3× the place's own radius, at least 50 m and at most 150 m (never smaller than its circle)
    public static let arrivalFactor = 3.0
    public static let arrivalMinM = 50.0
    public static let arrivalMaxM = 150.0

    /// nil = no zone: an automatic circle is 100 m or more already, and a drawn outline says exactly where the place is
    public static func arrivalZoneM(of place: PlaceInfo) -> Double? {
        guard place.outline == nil, let r = place.radiusM else { return nil }
        return max(r, min(arrivalMaxM, max(arrivalMinM, r * arrivalFactor)))
    }

    /// Where a ride arrived. In this order: the place that holds the last good fix; a place that held any good fix of the last
    /// minute (the ride must still end within `arrivalMaxM` of it, so riding past a place is no arrival); the place whose arrival
    /// zone holds the last good fix. The nearest place wins each time.
    public static func arrival(last: GeoPoint, lastFixes: [GeoPoint], in places: [PlaceInfo], tripLengthM: Double) -> PlaceInfo? {
        if let p = nearest(to: last, in: places, tripLengthM: tripLengthM) { return p }
        func closest(_ list: [PlaceInfo]) -> PlaceInfo? {
            list.min { Geo.distanceM(last, $0.point) < Geo.distanceM(last, $1.point) }
        }
        let touched = places.filter { p in
            lastFixes.contains { reaches(p, $0, tripLengthM: tripLengthM) && Geo.distanceM($0, last) <= arrivalMaxM }
        }
        if let p = closest(touched) { return p }
        return closest(places.filter { p in arrivalZoneM(of: p).map { Geo.distanceM(last, p.point) <= $0 } ?? false })
    }

    /// Overlaps → the nearest place wins (M11). nil when no place reaches the point.
    public static func nearest(to point: GeoPoint, in places: [PlaceInfo], tripLengthM: Double) -> PlaceInfo? {
        var best: (place: PlaceInfo, d: Double)?
        for p in places {
            let d = Geo.distanceM(point, p.point)
            if reaches(p, point, tripLengthM: tripLengthM), best == nil || d < best!.d {
                best = (p, d)
            }
        }
        return best?.place
    }
}
