import CorckieCore
import SwiftUI

/// B81 (hotfix 103.081126.02): Settings → Ride not recorded. One question, one button; the app says the cause when it can tell.
struct MissedRideView: View {
    @State private var when: MissedRideWhen = .justNow
    @State private var roughStart = Date().addingTimeInterval(-3 * 3600)
    @State private var saved = false
    @State private var cause: String?
    @State private var saving = false

    var body: some View {
        List {
            Section {
                Picker("When did you ride?", selection: $when) {
                    ForEach(MissedRideWhen.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: when) { _, w in
                    let base = w == .yesterday ? Date().addingTimeInterval(-86_400) : Date().addingTimeInterval(-3 * 3600)
                    roughStart = base
                    saved = false
                }
                if when != .justNow {
                    DatePicker("Started about", selection: $roughStart, displayedComponents: .hourAndMinute)
                }
            } header: {
                Text("When did you ride?")
            }
            .glassRows()

            Section {
                if saved {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(cause == nil ? "Saved" : "Found it", systemImage: "checkmark.circle.fill").bounceOnce(saved).foregroundStyle(.green).font(.headline)
                        Text(cause ?? "Saved. It goes with your next export.").font(.subheadline)
                    }
                    .padding(.vertical, 4)
                } else {
                    Button {
                        save()
                    } label: {
                        Label(saving ? "Saving\u{2026}" : "Save report", systemImage: "square.and.arrow.down")
                    }
                    .disabled(saving)
                }
            }
            .glassRows()
        }
        .glassList()
        .navigationTitle("Ride not recorded?")
        .navigationBarTitleDisplayMode(.inline)
        .screen("Ride not recorded")
    }

    private func save() {
        saving = true
        let start = when == .justNow ? nil : Self.roughStartMs(when, roughStart)
        let w = when
        DispatchQueue.main.async {
            cause = MissedRideReports.save(when: w, roughStartMs: start, auto: false)
            saving = false
            saved = true
            Haptics.success()
            SoundPlayer.shared.play(.saved)
        }
    }

    /// The picked clock time on today (or yesterday)
    static func roughStartMs(_ when: MissedRideWhen, _ time: Date) -> Int64 {
        let cal = Calendar.current
        let day = when == .yesterday ? cal.date(byAdding: .day, value: -1, to: Date())! : Date()
        let c = cal.dateComponents([.hour, .minute], from: time)
        let d = cal.date(bySettingHour: c.hour ?? 0, minute: c.minute ?? 0, second: 0, of: day) ?? time
        return Int64(d.timeIntervalSince1970 * 1000)
    }
}

/// N13-1 (batch 13, owner 24 Nov): "Send a ride report", the first row of Settings. One press prepares it, the same row then shares it.
/// The line about places is always there. Pressing and holding offers the two private versions (N5-1).
struct SendReportSection: View {
    @State private var result: LogExporter.Result?
    @State private var madeAt = Date.distantPast
    @State private var making = false
    @State private var error: String?

    var body: some View {
        Section {
            if let r = result {
                ShareLink(item: r.url) {
                    Label("Report ready \u{00B7} Share", systemImage: "square.and.arrow.up").squircle(Theme.ok)
                }
                .contextMenu { levels }
            } else {
                Button { make(.full) } label: {
                    HStack {
                        Label(making ? "Preparing\u{2026}" : "Send a ride report", systemImage: "doc.text").squircle(Theme.accent)
                        Spacer()
                        if making {
                            ProgressView()
                        } else {
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .foregroundStyle(.primary)
                .disabled(making)
                .contextMenu { levels }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(RideReport.disclaimer)
                if let error { Text(error).foregroundStyle(Theme.danger) }
            }
        }
        .glassRows()
        .onAppear { if Date().timeIntervalSince(madeAt) > 600 { result = nil } }     // an old report is not the one to send
    }

    @ViewBuilder private var levels: some View {
        Button("Without names and places") { make(.trimmed) }
        Button("Without any GPS") { make(.noGPS) }
    }

    private func make(_ level: PrivacyLevel) {
        guard !making else { return }
        making = true
        result = nil
        error = nil
        Task { @MainActor in
            do {
                result = try await LogExporter.make(level: level)
                madeAt = Date()
                Haptics.success()
            } catch {
                self.error = "The report could not be made: \(error.localizedDescription)"
                Log.error(source: "export", "Ride report: \(error.localizedDescription)")
            }
            making = false
        }
    }
}

/// The same row on its own screen (Home's crash card)
struct SendReportView: View {
    var body: some View {
        List { SendReportSection() }
            .glassList()
            .navigationTitle("Ride report")
            .navigationBarTitleDisplayMode(.inline)
            .screen("Ride report")
    }
}
