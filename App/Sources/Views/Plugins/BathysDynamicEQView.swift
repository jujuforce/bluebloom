import SwiftUI

struct BathysDynamicEQView: View {
    let protection: BathysDynamicEQ
    let editing: Bool
    let setLocked: (Bool) -> Void
    let check: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Protect Focal EQ", isOn: Binding(get: { protection.locked }, set: setLocked))
                .toggleStyle(.switch)
                .disabled(editing || protection.status == .checking)
            if protection.locked {
                HStack {
                    Text("Dynamic").fontWeight(.medium)
                    Spacer()
                    if protection.status == .checking { ProgressView().controlSize(.mini) }
                    Button("Check EQ", action: check)
                        .disabled(protection.status == .checking || editing)
                }
                message
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 12))
        .controlSize(.small)
    }

    @ViewBuilder
    private var message: some View {
        switch protection.status {
        case .idle:
            Text("EQ edits are locked in Blue Bloom. Use Focal & Naim to restore the full curve.")
        case .checking:
            Text("Checking all 23 values…")
        case .matched:
            Label("All 23 values matched at the last check.", systemImage: "checkmark.circle")
        case .different:
            Text("Different EQ. Select Dynamic in Focal & Naim, then check again.")
        case .failed:
            Text("Couldn’t read all 23 values. Try again.")
        }
    }
}
