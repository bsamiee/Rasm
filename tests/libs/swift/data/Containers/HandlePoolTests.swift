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
                        let taken = handle.flatMap { handle in try? pool.take(handle).number }
                        expectNoDifference(taken, handle.flatMap { handle in held.removeValue(forKey: handle) })
                    case .double(let age):
                        let handle = issued.dropLast(age).last
                        let doubled = handle.flatMap { handle in
                            try? pool.mutate(handle) { token in
                                token.number &*= 2
                                return token.number
                            }
                        }
                        let expected = handle.flatMap { handle in
                            held[handle]? &*= 2
                            return held[handle]
                        }
                        expectNoDifference(doubled, expected)
                    }
                }
                expectNoDifference(issued.map { handle in try? pool.read(handle) { token in token.number } }, issued.map { handle in held[handle] })
                expectNoDifference(Set(issued).count, issued.count)
                expectNoDifference(Set(pool.handles), Set(held.keys))
                expectNoDifference(pool.count, held.count)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aFullPoolNamesItsLimit() throws(HandlePoolError) {
        var pool = HandlePool<Int>(capacity: 1)
        _ = try pool.insert(4)
        #expect(throws: HandlePoolError.capacityExhausted(limit: 1)) { try pool.insert(5) }
    }

    @Test func refusesAHandleOfAnotherPool() throws(HandlePoolError) {
        var first = HandlePool<Token>()
        var second = HandlePool<Token>()
        let handle = try first.insert(Token(number: 1))
        _ = try second.insert(Token(number: 2))
        let failure = #expect(throws: HandlePoolError.self) { try second.remove(handle) }
        expectNoDifference(failure?.is(\.mismatchedPool), true)
        expectNoDifference(second.contains(handle), false)
        expectNoDifference(second.count, 1)
    }

    @Test func buildsAValueKnowingItsHandle() throws(HandlePoolError) {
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
