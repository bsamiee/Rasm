internal import CasePathsCore
internal import Containers
internal import CustomDump
internal import PropertyBased
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Token: ~Copyable { var number: Int }

private enum Operation: Sendable {
    case insert(Int)
    case refuse
    case take(age: Int)
    case double(age: Int)
}

private let operations = Gen.oneOf(Gen.int(in: 0...99).map(Operation.insert), Gen.always(Operation.refuse), Gen.int(in: 0...8).map(Operation.take), Gen.int(in: 0...8).map(Operation.double)).array(
    of: 0...60)

// --- [TESTS] ---------------------------------------------------------------------------

struct HandlePoolTests {
    @Test func eachHandleReachesItsOwnValueUntilThatIsTaken() async {
        await propertyCheck(
            input: operations,
            perform: { operations in
                var pool = HandlePool<Token>(capacity: 5)
                var issued: [HandlePool<Token>.Handle] = []
                var held: [HandlePool<Token>.Handle: Int] = [:]
                operations.forEach { operation in
                    switch operation {
                    case .insert(let number):
                        let handle = try? pool.insert(Token(number: number))
                        expectNoDifference(handle == nil, held.count == 5)
                        handle.map { handle in
                            issued.append(handle)
                            held[handle] = number
                        }
                    case .refuse: _ = try? pool.insert { (_: HandlePool<Token>.Handle) throws(HandlePoolError) -> Token in throw .capacityExhausted(limit: 0) }
                    case .take(let age):
                        issued.dropLast(age).last.map { handle in
                            let taken = try? pool.take(handle).number
                            expectNoDifference(taken, held.removeValue(forKey: handle))
                        }
                    case .double(let age):
                        issued.dropLast(age).last.map { handle in
                            _ = try? pool.mutate(handle) { token in token.number *= 2 }
                            held[handle] = held[handle].map { number in number * 2 }
                        }
                    }
                }
                expectNoDifference(issued.map { handle in try? pool.read(handle) { token in token.number } }, issued.map { handle in held[handle] })
                expectNoDifference(Set(issued).count, issued.count)
                expectNoDifference(Set(pool.handles), Set(held.keys))
                expectNoDifference(pool.count, held.count)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aFullPoolNamesItsLimit() throws {
        var pool = HandlePool<Int>(capacity: 1)
        _ = try pool.insert(4)
        let failure = #expect(throws: HandlePoolError.self) { _ = try pool.insert(5) }
        expectNoDifference(failure, .capacityExhausted(limit: 1))
    }

    @Test func refusesAHandleOfAnotherPool() throws {
        var first = HandlePool<Token>()
        var second = HandlePool<Token>()
        let handle = try first.insert(Token(number: 1))
        _ = try second.insert(Token(number: 2))
        let failure = #expect(throws: HandlePoolError.self) { try second.remove(handle) }
        expectNoDifference(failure?.is(\.mismatchedPool), true)
        expectNoDifference(second.contains(handle), false)
        expectNoDifference(second.count, 1)
    }

    @Test func buildsAValueKnowingItsHandle() throws {
        var numbers = HandlePool<Int>()
        var seen: HandlePool<Int>.Handle?
        let handle = try numbers.insert { (handle: HandlePool<Int>.Handle) throws(HandlePoolError) -> Int in
            seen = handle
            return 4
        }
        expectNoDifference(seen, handle)
        expectNoDifference(try numbers.take(handle), 4)
        expectNoDifference(numbers.isEmpty, true)
    }
}
