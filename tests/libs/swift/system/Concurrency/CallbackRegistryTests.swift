internal import Testing

@testable internal import Concurrency

// --- [TESTS] ---------------------------------------------------------------------------

struct CallbackRegistryTests {
    @Test func aCallbackAfterItsRegistrationWentFindsNoHandlerAndNoOther() {
        let registry = CallbackRegistry<String>()
        var first: CallbackRegistry<String>.Registration? = registry.register("first")
        let late = unsafe first?.context
        let second = registry.register("second")
        #expect(unsafe registry[late] == "first")
        first = nil
        #expect(unsafe registry[late] == nil)
        #expect(unsafe registry[second.context] == "second")
        #expect(unsafe registry[nil] == nil)
    }
}
