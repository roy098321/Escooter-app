import CorckieCore
import Foundation
import GRDB

/// N13-1 (batch 13; was B81's Export log): the zip behind "Send a ride report", at most 18 MB (`RideReport.capBytes`).
/// Always in it: README + manifest.json (what is in, why, what was left out) · database/ (every table; samples and raw packets are per
/// ride) · report/ (checks, error log, Bluetooth events, byte watch log, phone state, crash details, c8 ride files) · diary/ (7 days in
/// full, older days one line each) · missed-ride-reports/ · the 3 newest rides in full.
/// The rest of the room goes to rides/ by interest: when the zip is too big the least interesting rides lose their detail first
/// (`RideReport.reasons`, `ExportCap`). Nothing leaves the phone unless the rider shares it.
enum LogExporter {
    struct Result {
        var url: URL
        var bytes: Int
        var leftOut: String?
    }

    /// What only the main thread may read, taken before the work moves off it
    private struct Inputs {
        var database: AppDatabase?
        var c8Files: [URL]
        var missedRideFiles: [URL]
        var diaryFiles: [URL]
        var phoneState: String
        var scooterModel: String?
    }

    /// N5-1: `level` .trimmed / .noGPS make the private versions (no names, no locations near the rider's places; no diary or report files).
    @MainActor static func make(level: PrivacyLevel = .full) async throws -> Result {
        let fm = FileManager.default
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmm"
        let name = "CorckieApp-report-\(AppInfo.version)-\(f.string(from: Date()))"
        let folder = fm.temporaryDirectory.appendingPathComponent(name)
        try? fm.removeItem(at: folder)
        for sub in ["database", "rides", "report", "diary", "missed-ride-reports"] {
            try fm.createDirectory(at: folder.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        Diary.shared.note("report", "Ride report started")
        let full = level == .full
        if full { try Exporter.writeReportFiles(into: folder.appendingPathComponent("report")) }
        // the byte watch log and the Bluetooth events (the same part as in Export everything)
        if full, let logs = try? JSONEncoder().encode(ExportDevLogs.current()) {
            try? logs.write(to: folder.appendingPathComponent("report/dev-logs.json"))
        }
        let garage = GarageService.registry(AppModel.shared.database)
        let inputs = Inputs(database: AppModel.shared.database, c8Files: full ? C8Recorder.shared.exportFiles() : [],
                            missedRideFiles: MissedRideReports.files(), diaryFiles: Diary.shared.files(), phoneState: Diary.phoneState(),
                            scooterModel: garage.scooters.first { $0.id == garage.activeId }?.model)
        let result = try await Task.detached(priority: .userInitiated) { try build(folder, inputs, level) }.value
        Diary.shared.note("report", "Ride report made: \(result.bytes / 1024) KB" + (result.leftOut.map { " · \($0)" } ?? ""))
        return result
    }

    private static func build(_ folder: URL, _ inputs: Inputs, _ level: PrivacyLevel) throws -> Result {
        let fm = FileManager.default
        let full = level == .full
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        // 1. what is worth looking at
        let diary = diaryLines(inputs.diaryFiles)
        let rides = (try? inputs.database.map(reportRides)) ?? []
        let why = RideReport.reasons(rides, diary: diary, ownerReports: ownerReports(inputs.missedRideFiles))
        let always = RideReport.alwaysIn(rides)

        // 2. the database, and per ride its samples and raw packets
        var detail: [ExportCap.DetailFile] = []
        if let db = inputs.database {
            let enc = JSONEncoder()
            try db.writer.read { d in
                let placeZones = full ? [] : PrivacyTrim.zonesFromPlaces(try BundleTable.read(d, table: "place"))
                let tables = try String.fetchAll(d, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%' ORDER BY name")
                for t in tables where t != "ride_sample" && t != "raw_chunk" {
                    let raw = try BundleTable.read(d, table: t)
                    try enc.encode(full ? raw : PrivacyTrim.blank(raw)).write(to: folder.appendingPathComponent("database/\(t).json"))
                }
                for r in rides {
                    for (table, kind) in [("raw_chunk", ExportCap.DetailFile.Kind.raw), ("ride_sample", .samples)] {
                        // hotfix .13: the 1-s GPS track is where the rider went; only the Full level exports it
                        let keepTrack = table != "raw_chunk" || full
                        var rows = try BundleTable.read(d, table: table, where: keepTrack ? "rideId = ?" : "rideId = ? AND kind != 'track'",
                                                        arguments: [r.id])
                        if table == "ride_sample" { rows = PrivacyTrim.trimSamples(rows, level: level, placeZones: placeZones) }
                        guard !rows.rows.isEmpty else { continue }
                        let file = "rides/\(r.startAt)-\(r.id)-\(kind == .raw ? "raw" : "samples").json"
                        let data = try enc.encode(rows)
                        try data.write(to: folder.appendingPathComponent(file))
                        detail.append(ExportCap.DetailFile(name: file, atMs: r.startAt, kind: kind, bytes: data.count,
                                                           score: why[r.id]?.first?.rawValue ?? 0, keep: always.contains(r.id)))
                    }
                }
            }
        }

        // 3. the c8 ride files, the saved reports and the diary
        for file in inputs.c8Files {
            let target = "report/\(file.lastPathComponent)"
            try? fm.copyItem(at: file, to: folder.appendingPathComponent(target))
            let attrs = try? fm.attributesOfItem(atPath: file.path)
            let at = Int64(((attrs?[.modificationDate] as? Date) ?? Date()).timeIntervalSince1970 * 1000)
            detail.append(ExportCap.DetailFile(name: target, atMs: at, kind: .raw, bytes: (attrs?[.size] as? Int) ?? 0))
        }
        if full {
            for file in inputs.missedRideFiles {
                try? fm.copyItem(at: file, to: folder.appendingPathComponent("missed-ride-reports/\(file.lastPathComponent)"))
            }
            let bigDays = Set(rides.filter { (why[$0.id]?.first?.rawValue ?? 0) >= RideReport.keepDayFrom }.map { dayName($0.startAt) })
            try writeDiary(inputs.diaryFiles, into: folder.appendingPathComponent("diary"), nowMs: nowMs, alsoFull: bigDays)
        }

        // 4. zip; over the cap the least interesting detail goes first
        func finish(_ dropped: [ExportCap.DetailFile]) throws -> (url: URL, bytes: Int) {
            let gone = Set(dropped.map(\.name))
            let list = rides.sorted { $0.startAt > $1.startAt }.map { r in
                ReportManifest.Ride(id: r.id, startAt: r.startAt, why: (why[r.id] ?? []).map(\.why),
                                    inFull: detail.contains { $0.name.contains(r.id) } && !gone.contains { $0.contains(r.id) })
            }
            let manifest = ReportManifest(version: AppInfo.versionLine, createdAtMs: nowMs, level: level.rawValue, scooterModel: inputs.scooterModel,
                                          watchList: ReportFocus.current.map(\.title), thresholds: thresholds, rides: list,
                                          leftOut: dropped.map(\.name))
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(manifest).write(to: folder.appendingPathComponent("manifest.json"))
            try readme(inputs, dropped: dropped).write(to: folder.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
            let url = try Exporter.zipFolder(folder)
            return (url, (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0)
        }
        var dropped: [ExportCap.DetailFile] = []
        var zip = try finish(dropped)
        var tries = 0
        while zip.bytes > ExportCap.capBytes, tries < 8 {
            tries += 1
            let left = detail.filter { d in !dropped.contains(where: { $0.name == d.name }) }
            var more = ExportCap.toDrop(left, zipBytes: zip.bytes, rawBytes: folderBytes(folder))
            if more.isEmpty, let first = ExportCap.dropOrder(left).first { more = [first] }
            if more.isEmpty { break }
            for m in more { try? fm.removeItem(at: folder.appendingPathComponent(m.name)) }
            dropped += more
            zip = try finish(dropped)
        }
        try? fm.removeItem(at: folder)
        return Result(url: zip.url, bytes: zip.bytes, leftOut: leftOutLine(dropped))
    }

    // MARK: Parts

    private static func reportRides(_ db: AppDatabase) throws -> [ReportRide] {
        try db.writer.read { d in
            try Row.fetchAll(d, sql: """
                SELECT id, startAt, endAt, kind, status, endReason, scooterId, hasGps, ignoredReadings, mergeGroupId, trimStartAt, trimEndAt
                FROM ride ORDER BY startAt
                """).map { r -> ReportRide in
                let gps: Int? = r["hasGps"]
                let ignored: Int? = r["ignoredReadings"]
                let group: String? = r["mergeGroupId"]
                let trimStart: Int64? = r["trimStartAt"]
                let trimEnd: Int64? = r["trimEndAt"]
                return ReportRide(id: r["id"], startAt: r["startAt"], endAt: r["endAt"], kind: r["kind"], status: r["status"], endReason: r["endReason"],
                                  scooterId: r["scooterId"], hasGps: gps.map { $0 != 0 }, ignoredReadings: ignored ?? 0,
                                  merged: group != nil || trimStart != nil || trimEnd != nil)
            }
        }
    }

    /// The windows of the saved "Ride not recorded" reports
    private static func ownerReports(_ files: [URL]) -> [ClosedRange<Int64>] {
        files.compactMap { f in
            guard let data = try? Data(contentsOf: f), let r = try? JSONDecoder().decode(MissedRideReports.Report.self, from: data),
                  r.windowFrom <= r.windowTo else { return nil }
            return r.windowFrom...r.windowTo
        }
    }

    private static func diaryLines(_ files: [URL]) -> [DiaryLine] {
        files.flatMap { f -> [DiaryLine] in
            guard let text = try? String(contentsOf: f, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { DiaryLine.parse(String($0)) }.filter(RideReport.matters)
        }
    }

    private static func dayName(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    private static func writeDiary(_ files: [URL], into folder: URL, nowMs: Int64, alsoFull: Set<String>) throws {
        let oldest = dayName(nowMs - Int64(RideReport.fullDiaryDays - 1) * 86_400_000)
        var summary: [String] = []
        for file in files {
            let day = file.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "diary-", with: "")
            if day >= oldest || alsoFull.contains(day) {
                try? FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent))
                continue
            }
            var kinds: [String: Int] = [:]
            for l in ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n") {
                if let d = DiaryLine.parse(String(l)) { kinds[d.kind, default: 0] += 1 }
            }
            summary.append(RideReport.daySummary(day: day, kinds: kinds))
        }
        if !summary.isEmpty {
            try summary.joined(separator: "\n").write(to: folder.appendingPathComponent("older-days.txt"), atomically: true, encoding: .utf8)
        }
    }

    /// The rules that decide when a ride starts, ends and is kept, as this version has them
    private static let thresholds: [String: Double] = [
        "autostartKmh": T.t10AutostartKmh, "confirmGpsKmh": T.t12ConfirmGpsKmh, "cancelUnconfirmedS": T.t15CancelUnconfirmedS,
        "endDisconnectedS": T.t17EndDisconnectedS, "endNoGpsS": T.t18EndNoGpsS, "endStandstillS": T.t20EndStandstillS,
        "sameRideS": T.t21SameRideS, "goodFixM": T.t28GoodFixM, "sensorSilenceS": SensorWatch.silenceS,
        "advancePickMin": Double(AdvancePick.validMs) / 60_000
    ]

    private static func leftOutLine(_ dropped: [ExportCap.DetailFile]) -> String? {
        guard !dropped.isEmpty else { return nil }
        return "\(dropped.count) detail files not included (18 MB limit)"
    }

    private static func readme(_ inputs: Inputs, dropped: [ExportCap.DetailFile]) -> String {
        """
        CorckieApp ride report · \(AppInfo.versionLine) · \(Date().formatted(date: .abbreviated, time: .standard))
        manifest.json  what is in, why each ride is worth a look, what was left out
        database/  every table (rides incl. discarded, places, routes, charges, settings, error log, messages, odometer gaps, …)
        rides/     per ride: raw scooter packets and samples
        report/    checks, error log, Bluetooth events, byte watch log, phone state, crash details
        diary/     the last 7 days and the days something happened in full; older-days.txt has one line for every other day
        missed-ride-reports/  saved "Ride not recorded" reports (30 days)
        Phone now: \(inputs.phoneState)

        \(leftOutLine(dropped).map { "\($0). See leftOut in manifest.json." } ?? "Nothing left out.")

        """
    }

    private static func folderBytes(_ folder: URL) -> Int {
        let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        var total = 0
        while let u = e?.nextObject() as? URL { total += (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        return total
    }
}
