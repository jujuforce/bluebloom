// Keep preset values in band order, independent of the order or language of the plugin's controls.
import BlueBloomEngine
import Foundation

struct BathysEQ {
    static let pluginID = "app.bluebloom.focal-bathys"
    private let bands: [HeadsetControl]

    init?(controls: [HeadsetControl]) {
        let bands = (1...5).compactMap { index in
            controls.first { $0.key == "\(Self.pluginID)/eq-band-\(index)" && $0.kind == .slider && $0.write != nil }
        }
        guard bands.count == 5 else { return nil }
        self.bands = bands
    }

    var lastBandKey: String { bands[4].key }
    var resetKey: String { "\(Self.pluginID)/eq-reset-flat" }

    // Reject stale, pending and incomplete reads instead of filling missing bands with zero.
    func current(_ states: [String: HeadsetControlState]) -> [Double]? {
        let values = bands.compactMap { band -> Double? in
            guard let state = states[band.key], state.known == .confirmed, state.pending == .none, state.error == nil,
                  let number = state.value as? NSNumber, accepts(number, for: band) else { return nil }
            return number.doubleValue
        }
        return values.count == bands.count ? values : nil
    }

    // Validate the entire saved curve against the active plugin before issuing even one write.
    func changes(from current: [Double]?, to preset: [Double]?) -> [(HeadsetControl, NSNumber)] {
        guard let current, let preset, current.count == bands.count, preset.count == bands.count else { return [] }
        var changes: [(HeadsetControl, NSNumber)] = []
        for (index, band) in bands.enumerated() {
            let value = NSNumber(value: preset[index])
            guard accepts(value, for: band) else { return [] }
            if current[index] != preset[index] { changes.append((band, value)) }
        }
        return changes
    }

    private func accepts(_ value: NSNumber, for band: HeadsetControl) -> Bool {
        (band.normalizedValue(value) as? NSNumber)?.doubleValue == value.doubleValue
    }
}
