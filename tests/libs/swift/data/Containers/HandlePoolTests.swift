internal import CasePathsCore
internal import Containers
internal import CustomDump
internal import PropertyBased
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Token: ~Copyable, Editable {
    var number: Int
    var releases: Recorded<Int>?

    deinit { releases?.append(number) }
}

private enum Operation: Sendable {
    case insert(Int)
    case refuse
    case take(age: Int)
    case double(age: Int)
}

private enum EditOutcome: CaseIterable, Codable {
    case succeeded
    case refused
}

private func number(_ access: () throws(HandlePoolError) -> Int, sourceLocation: SourceLocation = #Testing::sourceLocation) -> Int? {
    do throws(HandlePoolError) { return try access() } catch {
        #expect(error.is(\.missingHandle), sourceLocation: sourceLocation)
        return nil
    }
}

private let operations = Gen.oneOf(Gen.int(in: 0...99).map(Operation.insert), Gen.always(Operation.refuse), Gen.int(in: 0...8).map(Operation.take), Gen.int(in: 0...8).map(Operation.double)).array(
    of: 0...60)

// --- [TESTS] ---------------------------------------------------------------------------

struct HandlePoolTests {
    @Test func eachHandleReachesItsOwnValueUntilThatIsTaken() async {
        await propertyCheck(
            input: operations,
            perform: { operations in
                let capacity = 5
                var pool = HandlePool<Token>(capacity: capacity)
                var issued: [HandlePool<Token>.Handle] = []
                var held: [HandlePool<Token>.Handle: Int] = [:]
                operations.forEach { operation in
                    let full = held.count == capacity
                    switch operation {
                    case .insert(let number):
                        do throws(HandlePoolError) {
                            let handle = try pool.insert(Token(number: number))
                            #expect(!full)
                            issued.append(handle)
                            held[handle] = number
                        } catch {
                            #expect(full)
                            expectNoDifference(error, .capacityExhausted(limit: capacity))
                        }
                    case .refuse:
                        #expect(throws: HandlePoolError.capacityExhausted(limit: full ? capacity : 0)) {
                            try pool.insert { (_: HandlePool<Token>.Handle) throws(HandlePoolError) -> Token in throw .capacityExhausted(limit: 0) }
                        }
                    case .take(let age):
                        let handle = issued.dropLast(age).last
                        expectNoDifference(handle.flatMap { key in number { () throws(HandlePoolError) in try pool.take(key).number } }, handle.flatMap { held.removeValue(forKey: $0) })
                    case .double(let age):
                        let handle = issued.dropLast(age).last
                        let doubled = handle.flatMap { handle in
                            number { () throws(HandlePoolError) in
                                try pool.mutate(handle) { token in
                                    token.number &*= 2
                                    return token.number
                                }
                            }
                        }
                        let expected = handle.flatMap { handle in
                            held[handle]? &*= 2
                            return held[handle]
                        }
                        expectNoDifference(doubled, expected)
                    }
                }
                expectNoDifference(issued.map { key in number { () throws(HandlePoolError) in try pool.read(key) { $0.number } } }, issued.map { held[$0] })
                expectNoDifference(Set(pool.handles), Set(held.keys))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func retiresFailedTakenAndForeignHandlesAndTransfersDestruction() throws {
        let releases = Recorded<Int>()
        var zero = HandlePool<Token>(capacity: 0)
        #expect(throws: HandlePoolError.capacityExhausted(limit: 0)) { try zero.insert(Token(number: 1, releases: releases)) }
        #expect(throws: HandlePoolError.capacityExhausted(limit: 0)) {
            try zero.insert { _ in
                Issue.record("Factory called")
                return Token(number: 2, releases: releases)
            }
        }
        expectNoDifference(releases.elements, [1])

        var pool = HandlePool<Token>(capacity: 1)
        var failed: HandlePool<Token>.Handle?
        #expect(throws: HandlePoolError.capacityExhausted(limit: 0)) {
            try pool.insert { (handle: HandlePool<Token>.Handle) throws(HandlePoolError) -> Token in
                failed = handle
                throw .capacityExhausted(limit: 0)
            }
        }
        let first = try #require(failed)
        #expect(pool.handles.isEmpty)
        var issued: HandlePool<Token>.Handle?
        let second = try pool.insert { handle in
            issued = handle
            return Token(number: 2, releases: releases)
        }
        #expect(issued == second)
        let taken = try pool.take(second)
        let third = try pool.insert(taken)
        [first, second].forEach { retired in
            let failure = #expect(throws: HandlePoolError.self) { try pool.read(retired) { $0.number } }
            #expect(failure?.is(\.missingHandle) == true)
        }
        var foreign = HandlePool<Token>()
        let foreignFailure = #expect(throws: HandlePoolError.self) { try foreign.remove(third) }
        #expect(foreignFailure?.is(\.mismatchedPool) == true)
        let refused = try pool.mutate(third) { _ in Result<Void, Refusal>.failure(Refusal()) }
        #expect(throws: Refusal()) { try refused.get() }
        expectNoDifference(try pool.read(third) { $0.number }, 2)
        expectNoDifference(releases.elements, [1])
        try pool.remove(third)
        expectNoDifference(releases.elements, [1, 2])
        _ = try pool.insert(Token(number: 3, releases: releases))
        _ = consume pool
        expectNoDifference(releases.elements, [1, 2, 3])
    }

    @Test func editingACopyKeepsTheOriginal() {
        struct Value: Editable { var number: Int }
        let original = Value(number: 1)
        let revised = original.with { $0.number += 1 }
        #expect(original.number == 1)
        #expect(revised.number == 2)
    }

    @Test(arguments: EditOutcome.allCases) private func editingConsumesTheTakenValueEvenWhenItThrows(outcome: EditOutcome) throws {
        let releases = Recorded<Int>()
        var pool = HandlePool<Token>()
        let token = try pool.take(try pool.insert(Token(number: 1, releases: releases)))
        let revised = token.with { $0.number += 1 }
        #expect(releases.elements.isEmpty)
        switch outcome {
        case .succeeded: _ = consume revised
        case .refused:
            do throws(Refusal) {
                _ = try revised.with { (value: inout Token) throws(Refusal) in
                    value.number += 1
                    throw Refusal()
                }
                Issue.record("The failed edit returned its value")
            } catch { #expect(error == Refusal()) }
        }
        expectNoDifference(releases.elements, [outcome == .refused ? 3 : 2])
    }
}
