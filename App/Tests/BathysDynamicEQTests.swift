import BlueBloomEngine
import Foundation
import XCTest

final class BathysDynamicEQTests: XCTestCase {
    // Independent wire values in selector order. 0x80e8 is unsigned 11 kHz × 3.
    private let words = [
        "01 FF 88",
        "10 00 0A", "11 00 F0", "12 00 78", "13 10 00",
        "20 00 0D", "21 03 CF", "22 FF D0", "23 16 64",
        "30 00 0D", "31 0A C8", "32 00 78", "33 0C CC",
        "40 00 0D", "41 34 BC", "42 00 60", "43 13 32",
        "50 00 0B", "51 80 E8", "52 00 78", "53 10 00",
    ]

    private var replies: [Data] {
        let header = "FF 01 00 "
        return (["02 00 0A 82 A0 00 01", "02 00 0A 82 94 00 01"] +
                words.map { "05 00 0A 82 9A 00 01 " + $0 }).map { HeadsetCommand.data(fromHex: header + $0)! }
    }

    @MainActor
    func testReadOnlyCheck() async {
        let eq = BathysDynamicEQ()
        var received = 0
        let expected = ["02 A0", "02 94"] + words.map { "02 9A 01 " + $0.prefix(2) }
        let frames = replies
        eq.check { command, reply in
            guard received < frames.count else { XCTFail("Extra command"); return }
            let index = received
            received += 1
            let body = HeadsetCommand.data(fromHex: expected[index])!
            var request = Data([0xFF, 1, 1, UInt8(body.count - 2), 0, 10]) + body
            request.append(request.reduce(0, ^))
            XCTAssertEqual(command.trigger, .button)
            XCTAssertEqual(command.retries, 0)
            XCTAssertEqual(command.channel, 0)
            XCTAssertNil(command.serviceUUID)
            XCTAssertEqual(command.steps.count, 2)
            XCTAssertEqual(command.steps.first?.kind, .send)
            XCTAssertEqual(command.firstPayload, request)
            XCTAssertEqual(command.steps.last?.kind, .expect)
            XCTAssertTrue(HeadsetCommandStep.pattern(command.steps.last!.pattern!, matches: frames[index]))
            reply(frames[index])
        }
        XCTAssertEqual(received, 23)
        XCTAssertEqual(eq.status, .matched)
        XCTAssertTrue(eq.locked)
    }

    @MainActor
    func testEveryWordMattersAndIncompleteReadsNeverMatch() async {
        let eq = BathysDynamicEQ()
        let frames = replies
        func run(_ responses: [Data]) -> BathysDynamicEQ.Status {
            var remaining = responses.makeIterator()
            eq.check { _, reply in reply(remaining.next()) }
            return eq.status
        }
        for i in frames.indices {
            var changed = frames
            changed[i][changed[i].count - 1] ^= 1
            XCTAssertEqual(run(changed), .different, "Field \(i) was ignored")
        }
        XCTAssertEqual(run(Array(frames.dropLast())), .failed)
        var wrong = frames
        wrong[2][10] = 2 // wrong selector
        XCTAssertEqual(run(wrong), .failed)
        wrong = frames
        wrong[0][8] = 5 // refused
        XCTAssertEqual(run(wrong), .failed)
        wrong = frames
        wrong[0][2] = 1
        wrong[0].append(wrong[0].reduce(0, ^))
        XCTAssertEqual(run(wrong), .matched)
        wrong[0][10] ^= 1
        XCTAssertEqual(run(wrong), .failed)
        wrong = frames
        wrong[2].append(frames[3])
        XCTAssertEqual(run(wrong), .failed)
    }

    @MainActor
    func testLockAndSessionChange() async {
        XCTAssertTrue(BathysDynamicEQ.supports("Bathys MG"))
        XCTAssertTrue(BathysDynamicEQ.supports(" Focal Bathys Mg "))
        XCTAssertFalse(BathysDynamicEQ.supports("Bathys"))
        XCTAssertFalse(BathysDynamicEQ.supports("Bathys MG clone"))
        let eq = BathysDynamicEQ()
        for id in ["user-eq", "eq-reset-flat"] + (1...5).map({ "eq-band-\($0)" }) {
            XCTAssertTrue(eq.blocks("\(BathysEQ.pluginID)/\(id)"))
        }
        for id in ["anc-level", "anc-mode", "logo-led"] {
            XCTAssertFalse(eq.blocks("\(BathysEQ.pluginID)/\(id)"))
        }
        XCTAssertFalse(eq.blocks("another.plugin/eq-band-1"))
        eq.setLocked(false)
        XCTAssertFalse(eq.blocks(BathysDynamicEQ.toggleKey))
        eq.check { _, _ in XCTFail("Unlocked EQ can be edited while reading") }
        eq.reset()
        XCTAssertTrue(eq.locked)
        var delayed: ((Data?) -> Void)?
        eq.check { _, reply in delayed = reply }
        XCTAssertEqual(eq.status, .checking)
        eq.setLocked(false)
        XCTAssertTrue(eq.locked)
        eq.check { _, _ in XCTFail("Concurrent check") }
        eq.reset()
        delayed?(replies[0])
        XCTAssertEqual(eq.status, .idle)
    }
}
