internal import AppKit
internal import CustomDump
internal import Keyboard
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func event(_ type: NSEvent.EventType = .systemDefined, subtype: Int16 = 8, data: Int, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
    try #require(NSEvent.otherEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, subtype: subtype, data1: data, data2: -1))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct MediaKeyTests {
    @Test(arguments: [
        (0x0000_0A00, MediaKey.volumeUp, MediaKey.Event.Phase.pressed), (0x0001_0A01, .volumeDown, .repeated), (0x0007_0B00, .mute, .released), (0x0010_0A00, .play, .pressed),
        (0x0016_0B00, .illuminationDown, .released)
    ]) func readsAKeyOfTheTopRow(data: Int, key: MediaKey, phase: MediaKey.Event.Phase) throws {
        let read = try #require(MediaKey.Event(try event(data: data, flags: [.shift, .option, .capsLock])))
        expectNoDifference(read.key, key)
        expectNoDifference(read.phase, phase)
        expectNoDifference(read.modifiers, [.shift, .option])
    }

    @Test func refusesWhatIsNoMediaKey() throws {
        let events = try [event(subtype: 7, data: 0x0000_0A00), event(.applicationDefined, data: 0x0000_0A00), event(data: 0x0000_0C00), event(data: 0x0063_0A00)]
        expectNoDifference(events.map { event in MediaKey.Event(event) }, [nil, nil, nil, nil])
    }
}
