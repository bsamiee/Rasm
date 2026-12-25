internal import CasePathsCore
internal import Containers
internal import CustomDump
internal import PropertyBased
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Token: ~Copyable { var number: Int }

private enum Operation: Sendable {
    case insert(Int)
    case fail
    case take(Int)
    case double(Int)
    case read(Int)
}

private let operations = Gen.oneOf(
    Gen.int(in: 0...99).map(Operation.insert), Gen.always(Operation.fail), Gen.int(in: 0...30).map(Operation.take), Gen.int(in: 0...30).map(Operation.double), Gen.int(in: 0...30).map(Operation.read)
).array(of: 0...60)

private func number(_ handle: HandlePool<Token>.Handle, in pool: borrowing HandlePool<Token>) -> Int? {
    switch Result(catching: { () throws(HandlePoolError) in try pool.read(handle) { token in token.number } }) {
    case .success(let number): number
    case .failure: nil
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct HandlePoolTests {
    @Test func holdsWhatADictionaryOfEveryHandleHolds() async {
        await propertyCheck(
            input: operations,
            perform: { operations in
                var pool = HandlePool<Token>(capacity: 5)
                var issued: [HandlePool<Token>.Handle] = []
                var model: [HandlePool<Token>.Handle: Int] = [:]
                operations.forEach { operation in
                    let index: (Int) -> Int? = { position in issued.isEmpty ? nil : position % issued.count }
                    switch operation {
                    case .insert(let number):
                        switch Result(catching: { () throws(HandlePoolError) in try pool.insert(Token(number: number)) }) {
                        case .success(let handle):
                            expectNoDifference(issued.contains(handle), false)
                            issued.append(handle)
                            model[handle] = number
                        case .failure(let failure):
                            expectNoDifference(failure, .capacityExhausted(limit: 5))
                            expectNoDifference(model.count, 5)
                        }
                    case .fail:
                        let failure = #expect(throws: HandlePoolError.self) {
                            _ = try pool.insert { (_: HandlePool<Token>.Handle) throws(HandlePoolError) -> Token in throw .capacityExhausted(limit: 0) }
                        }
                        expectNoDifference(failure, .capacityExhausted(limit: model.count == 5 ? 5 : 0))
                    case .take(let position):
                        index(position).map { index in
                            let taken: Int? =
                                switch Result(catching: { () throws(HandlePoolError) in try pool.take(issued[index]).number }) {
                                case .success(let number): number
                                case .failure: nil
                                }
                            expectNoDifference(taken, model.removeValue(forKey: issued[index]))
                        }
                    case .double(let position):
                        index(position).map { index in
                            _ = Result { () throws(HandlePoolError) in try pool.mutate(issued[index]) { token in token.number *= 2 } }
                            model[issued[index]] = model[issued[index]].map { number in number * 2 }
                        }
                    case .read(let position): index(position).map { index in expectNoDifference(number(issued[index], in: pool), model[issued[index]]) }
                    }
                    expectNoDifference(pool.count, model.count)
                    expectNoDifference(Set(pool.handles), Set(model.keys))
                }
                expectNoDifference(issued.map { handle in number(handle, in: pool) }, issued.map { handle in model[handle] })
            }, sourceLocation: #Testing::sourceLocation)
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
