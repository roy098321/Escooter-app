import CorckieCore
import SwiftUI

/// N12-11 (mock reports/mocks/days_left.png, owner 12 Dec): how long a directly installed CorckieApp keeps opening, in the middle of
/// Home's top bar. Sand, orange from 2 days, red on the last day. A tap shows the date and "I refreshed it". The rules are in Core
/// (`AppExpiry`, unit tested); `EdgeWatch` gives no date on TestFlight and App Store builds, so the pill is never there.
struct DaysLeftPill: View {
    let expiryMs: Int64
    let nowMs: Int64
    var action: () -> Void

    var body: some View {
        let d = AppExpiry.daysLeft(expiryMs: expiryMs, nowMs: nowMs)
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "clock").font(.footnote.weight(.semibold))
                Text(d.text).font(.subheadline.weight(.semibold)).monospacedDigit().lineLimit(1)
            }
            .fixedSize()
            .padding(.horizontal, 12)
            .frame(height: 32)
            .foregroundStyle(ink(d.level))
            .background(fill(d.level), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("CorckieApp: \(d.text)")
        .accessibilityHint("Shows the date")
    }

    private func fill(_ l: AppExpiry.DaysLeft.Level) -> Color {
        switch l {
        case .calm: return Theme.card
        case .soon, .passed: return Theme.accent
        case .last: return Theme.danger
        }
    }

    private func ink(_ l: AppExpiry.DaysLeft.Level) -> Color {
        switch l {
        case .calm: return Theme.muted
        case .soon, .passed: return Theme.onAccent
        case .last: return .white
        }
    }
}

/// The date and the one button
struct DaysLeftSheet: View {
    let expiryMs: Int64
    let nowMs: Int64
    var onRefreshed: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(AppExpiry.stopsLine(expiryMs: expiryMs, nowMs: nowMs, utcOffsetMin: TimeZone.current.secondsFromGMT() / 60)).font(.headline)
            Text(AppExpiry.refreshLine).font(.subheadline).foregroundStyle(.secondary)
            Button(action: onRefreshed) {
                Text(AppExpiry.refreshedButton).font(.headline).foregroundStyle(Theme.onAccent)
                    .frame(maxWidth: .infinity, minHeight: DS.hit)
                    .background(Theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 10)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .presentationDetents([.height(210), .medium])
        .presentationDragIndicator(.visible)
    }
}
