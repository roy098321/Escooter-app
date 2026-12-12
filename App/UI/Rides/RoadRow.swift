import CorckieCore
import SwiftUI

/// N12-10 (mock reports/mocks/wet_toggle.gif): "Road" with ONE button, Dry (grey) or Wet (blue). One press turns it over and saves;
/// the button inflates and settles back. Reduce Motion: only the colour changes.
struct RoadRow: View {
    let state: RoadState
    var onToggle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var inflated = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Road").font(.headline)
                Text(state.line).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button {
                onToggle()
                guard !reduceMotion else { return }
                withAnimation(.easeOut(duration: 0.12)) { inflated = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    withAnimation(.spring(duration: 0.4, bounce: 0.45)) { inflated = false }
                }
            } label: {
                Text(state.title)
                    .font(.headline)
                    .foregroundStyle(state.isWet ? Color.white : Color.primary)
                    .frame(minWidth: 92, minHeight: DS.hit)
                    .background(state.isWet ? Theme.wet : Theme.chip, in: Capsule())
                    .scaleEffect(inflated ? 1.18 : 1)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Road: \(state.title)")
            .accessibilityHint("Changes it to \(state.isWet ? "dry" : "wet")")
        }
        .padding(16)
        .glassCard(padding: 0)
        .animation(.easeInOut(duration: 0.2), value: state.isWet)
    }
}
