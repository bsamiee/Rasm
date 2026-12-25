internal import CoreGraphics
internal import CustomDump
internal import Pointer
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct MouseButtonTests {
    @Test(arguments: [
        (CGEventType.leftMouseDown, UInt32(0), MouseButton.Phase.down), (.leftMouseDragged, 0, .dragged), (.leftMouseUp, 0, .up), (.rightMouseDown, 1, .down), (.rightMouseDragged, 1, .dragged),
        (.rightMouseUp, 1, .up), (.otherMouseDown, 2, .down), (.otherMouseDragged, 4, .dragged), (.otherMouseUp, 31, .up)
    ]) func readsTheButtonAndPhaseOfAnEvent(type: CGEventType, number: UInt32, phase: MouseButton.Phase) throws {
        let native = try #require(CGMouseButton(rawValue: number))
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: native))
        let button = try #require(MouseButton(rawValue: Int(number)))
        expectNoDifference(MouseButton.Change(event.type, buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber)), .button(button, phase))
    }

    @Test(arguments: [(CGEventType.mouseMoved, Int64(0)), (.scrollWheel, 0), (.otherMouseDown, 1), (.otherMouseDown, -1), (.otherMouseDown, 32)]) func refusesAnEventThatPressesNoButton(
        type: CGEventType, number: Int64
    ) { expectNoDifference(MouseButton.Change(type, buttonNumber: number), nil) }
}
