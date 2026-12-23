import BlueBloomEngine
import SwiftUI

struct BathysEQPresetsView: View {
    let eq: BathysEQ
    let states: [String: HeadsetControlState]
    let setValue: (Any, HeadsetControl) -> Void

    @AppStorage("BathysEQPresets") private var archive = Data()
    @State private var selected = ""
    @State private var draft = ""
    @State private var confirmingDelete = false

    private var presets: [String: [Double]] {
        get { (try? JSONDecoder().decode([String: [Double]].self, from: archive)) ?? [:] }
        nonmutating set {
            if let data = try? JSONEncoder().encode(newValue) { archive = data }
        }
    }

    var body: some View {
        let saved = presets
        let current = eq.current(states)
        let changes = eq.changes(from: current, to: saved[selected])
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 6) {
            Text("Gain presets").font(.system(size: 12, weight: .medium))
            Text("These presets save only the five gains.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !saved.isEmpty {
                HStack(spacing: 6) {
                    if confirmingDelete {
                        Text(verbatim: selected).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Button("Cancel") { confirmingDelete = false }
                        Button("Delete", role: .destructive) {
                            presets[selected] = nil
                            selected = ""
                            confirmingDelete = false
                        }
                    } else {
                        Picker("Gain presets", selection: $selected) {
                            Text("Select a preset").tag("")
                            ForEach(saved.keys.sorted(), id: \.self) { key in
                                Text(verbatim: key).tag(key)
                            }
                        }
                        .labelsHidden()
                        Button("Apply") {
                            for (band, value) in changes { setValue(value, band) }
                        }
                        .disabled(changes.isEmpty)
                        Button { confirmingDelete = true } label: { Image(systemName: "trash") }
                            .accessibilityLabel(Text("Delete"))
                            .disabled(saved[selected] == nil)
                    }
                }
            }
            HStack(spacing: 6) {
                TextField("Preset name", text: $draft)
                Button("Save") {
                    guard let current else { return }
                    presets[name] = current
                    selected = name
                    draft = ""
                }
                .disabled(name.isEmpty || saved[name] != nil || current == nil)
            }
            .disabled(confirmingDelete)
            if current == nil {
                Text("Waiting for all five EQ bands.").foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
        .font(.system(size: 11))
    }
}
