internal import CoreGraphics
internal import CustomDump
internal import Interface
internal import PropertyBased
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private let coordinates = Gen.double(in: -500...500).array(of: 0...160)

private func items(_ coordinates: [Double]) -> [(id: Int, bounds: CGRect)] {
    stride(from: 0, to: coordinates.count - 3, by: 4).map { start in
        (id: start, bounds: CGRect(x: coordinates[start], y: coordinates[start + 1], width: abs(coordinates[start + 2]) / 6, height: abs(coordinates[start + 3]) / 6))
    }
}

private func distance(_ rect: CGRect, _ point: CGPoint) -> CGFloat { hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY)) }

// --- [TESTS] ---------------------------------------------------------------------------

struct SpatialIndexTests {
    @Test func queriesAnswerWhatAPassOverEveryRectangleAnswers() async {
        await propertyCheck(
            input: coordinates, coordinates, Gen.double(in: -600...600), Gen.double(in: 0...300),
            perform: { placed, moved, x, reach in
                var model = items(placed)
                var index = SpatialIndex(model)
                let changes = items(moved).filter { change in !change.id.isMultiple(of: 3) }
                let removed = Set(model.map(\.id).filter { id in id % 5 == 1 })
                changes.forEach { change in
                    switch model.firstIndex(where: { $0.id == change.id }) {
                    case let position?: model[position].bounds = change.bounds
                    case nil: model.append(change)
                    }
                }
                index.update(changes)
                model.removeAll { removed.contains($0.id) }
                index.remove(removed)

                let point = CGPoint(x: x, y: -x / 2)
                let query = CGRect(x: point.x, y: point.y, width: reach, height: reach / 2)
                let ranked = model.enumerated().map { (distance: distance($0.element.bounds, point), order: $0.offset, id: $0.element.id) }.sorted { first, second in
                    (first.distance, first.order) < (second.distance, second.order)
                }
                expectNoDifference(index.entries.map(\.id), model.map(\.id))
                expectNoDifference(
                    index.entries(intersecting: query).map(\.id),
                    model.filter { $0.bounds.minX <= query.maxX && $0.bounds.maxX >= query.minX && $0.bounds.minY <= query.maxY && $0.bounds.maxY >= query.minY }.map(\.id))
                expectNoDifference(index.matches(within: reach, of: point).map(\.entry.id), ranked.filter { $0.distance <= reach }.map(\.id))
                expectNoDifference(index.nearest(to: point) { !$0.id.isMultiple(of: 8) }?.entry.id, ranked.first { !$0.id.isMultiple(of: 8) }?.id)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func theNearestEntryIsFoundWithoutAskingEveryEntry() {
        let index = SpatialIndex(points: (0..<1_000).map { (id: $0, point: CGPoint(x: $0, y: 0)) })
        var asked = 0
        let match = index.nearest(to: CGPoint(x: 731.9, y: 3)) { _ in
            asked += 1
            return true
        }
        expectNoDifference(match?.entry.id, 732)
        #expect(asked < 20)
    }

    @Test(arguments: [CGRect.null, .infinite, CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1)]) func anEntryWithoutAPlaceLeavesTheIndex(bounds: CGRect) {
        var index = SpatialIndex([(id: 1, bounds: CGRect(x: 0, y: 0, width: 10, height: 10)), (id: 2, bounds: CGRect(x: 20, y: 0, width: 10, height: 10))])
        index.update([(id: 1, bounds: bounds)])
        expectNoDifference(index.entries.map(\.id), [2])
        expectNoDifference(index.contentBounds, CGRect(x: 20, y: 0, width: 10, height: 10))
    }
}
