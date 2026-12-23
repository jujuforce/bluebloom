// The MG's Dynamic preset is a parametric curve. Check the original words before
// any slider normalization. Only the Focal app is responsible for restoring it.
import BlueBloomEngine
import Foundation
import Observation

@MainActor
@Observable
final class BathysDynamicEQ {
    enum Status { case idle, checking, matched, different, failed }

    // Unlocking applies only to the current connection. The lock never writes a setting.
    private(set) var locked = true
    private(set) var status = Status.idle
    @ObservationIgnored private var generation = 0

    static func supports(_ name: String?) -> Bool {
        guard let name else { return false }
        let words = name.lowercased().split(whereSeparator: \.isWhitespace)
        return words == ["bathys", "mg"] || words == ["focal", "bathys", "mg"]
    }

    static let toggleKey = "\(BathysEQ.pluginID)/user-eq"

    static func isEQ(_ key: String) -> Bool {
        key == toggleKey || key.hasPrefix("\(BathysEQ.pluginID)/eq-")
    }

    func blocks(_ key: String) -> Bool { locked && Self.isEQ(key) }

    func reset() {
        generation += 1
        status = .idle
        locked = true
    }

    func setLocked(_ value: Bool) {
        guard status != .checking else { return }
        locked = value
        status = .idle
    }

    typealias Exchange = (HeadsetCommand, @escaping (Data?) -> Void) -> Void

    // One getter per operation, using the normal control queue and its rate limit.
    // A disconnected or replaced session must never resume on different headphones.
    func check(using exchange: @escaping Exchange) {
        guard locked, status != .checking else { return }
        generation += 1
        status = .checking
        read(0, matches: true, generation: generation, using: exchange)
    }

    private func read(_ index: Int, matches: Bool, generation: Int, using exchange: @escaping Exchange) {
        guard index < Self.checks.count else {
            status = matches ? .matched : .different
            return
        }
        let check = Self.checks[index]
        exchange(check.command) { [weak self] reply in
            guard let self, self.generation == generation, self.status == .checking else { return }
            guard let reply, let match = check.matches(reply) else {
                self.status = .failed
                return
            }
            self.read(index + 1, matches: matches && match, generation: generation, using: exchange)
        }
    }

    private static let checks: [Check] = {
        var result = [Check(opcode: 0xA0, target: 1), Check(opcode: 0x94, target: 1)] // EQ on, bank 1
        result.append(Check(selector: 0x01, word: -2 * 60)) // global gain
        // Filter ID, frequency (Hz), gain (tenths of a dB), exact Q readback.
        // Shelf Q reads as 4096 on the MG. Keep the device words, not rounded nominal Q.
        let bands = [(10, 80, 20, 4096), (13, 325, -8, 5732), (13, 920, 20, 3276),
                     (13, 4500, 16, 4914), (11, 11000, 20, 4096)]
        for (index, (filter, hz, tenths, q)) in bands.enumerated() {
            for (field, word) in [filter, hz * 3, tenths * 6, q].enumerated() {
                result.append(Check(selector: UInt8((index + 1) * 16 + field), word: word))
            }
        }
        return result
    }()

    private struct Check {
        let opcode: UInt8
        let parameters: [UInt8]
        let target: [UInt8]

        init(opcode: UInt8, target: UInt8) {
            self.opcode = opcode
            parameters = []
            self.target = [target]
        }

        init(selector: UInt8, word: Int) {
            opcode = 0x9A
            parameters = [1, selector]
            target = [UInt8(truncatingIfNeeded: word >> 8), UInt8(truncatingIfNeeded: word)]
        }

        // Successful GAIA response, including the echoed bank and parameter where applicable.
        private var response: [UInt8] {
            [UInt8(1 + parameters.count + target.count), 0, 10, 0x82, opcode, 0] + parameters
        }

        var command: HeadsetCommand {
            var bytes: [UInt8] = [0xFF, 1, 1, UInt8(parameters.count), 0, 10, 2, opcode]
            bytes += parameters
            bytes.append(bytes.reduce(0, ^))
            let send = HeadsetCommandStep()
            send.kind = .send
            send.payload = Data(bytes)
            let expect = HeadsetCommandStep()
            expect.kind = .expect
            expect.pattern = "FF 01 ?? " + HeadsetCommand.hex(from: Data(response)) + String(repeating: " ??", count: target.count)
            expect.seconds = 1.5
            let command = HeadsetCommand()
            command.identifier = "\(BathysEQ.pluginID)/check-eq-\(opcode)-\(parameters.last ?? 0)"
            command.name = "Bathys MG EQ"
            command.trigger = .button
            command.steps = [send, expect]
            return command
        }

        // A missing, malformed, ambiguous or refused response is inconclusive, never a mismatch.
        func matches(_ data: Data) -> Bool? {
            let bytes = Array(data)
            guard bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 1, bytes[2] <= 1,
                  bytes.count == 3 + response.count + target.count + Int(bytes[2]),
                  bytes.dropFirst(3).starts(with: response),
                  bytes[2] == 0 || bytes.reduce(0, ^) == 0 else { return nil }
            return bytes.dropFirst(3 + response.count).starts(with: target)
        }
    }
}
