internal import Algorithms
internal import Charts
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Testing

@testable internal import Canvas

// --- [FIXTURES] ------------------------------------------------------------------------

private func samples(_ positions: some Sequence<Double>, _ value: (Double) -> Double?) -> [ChartSeries<Double>.Sample] { positions.map { position in .init(position, value(position)) } }

extension ChartData.LineMarks { fileprivate var count: Int { lines.count + bridges.count + points.count } }

// --- [TESTS] ---------------------------------------------------------------------------

struct ChartDataTests {
    // --- [SERIES]

    @Test func seriesOfOneNameStayApartAndNoRunCrossesAMissingSample() {
        let data: ChartData<Double> = [ChartSeries("Heat", samples: [.init(0, 10), .init(1, nil), .init(2, 30)]), ChartSeries("Heat", samples: [.init(0, 20)])]
        expectNoDifference(data.observations.map(\.series), [0, 0, 1])
        expectNoDifference(Set(data.observations.map(\.run)).count, 3)
        expectNoDifference(data.lineMarks(in: nil, columns: 10).bridges.map(\.position), [0, 2])
        expectNoDifference(data.positions.filter { position in data.readings[position] == nil }, [1])
    }

    @Test func statedIdentifierIsKeptByItsFirstSeriesAlone() {
        let samples: [ChartSeries<Double>.Sample] = [.init(0, 10)]
        let data: ChartData<Double> = [ChartSeries("CPU", samples: samples), ChartSeries("CPU", samples: samples, id: 0), ChartSeries("CPU", samples: samples, id: 0)]
        expectNoDifference(data.series.map(\.id), [1, 0, 3])
    }

    // --- [THINNING]

    @Test(arguments: [false, true]) func thinnedLineKeepsEveryColumnsEndsAndExtremes(descends: Bool) {
        var generator = SeededGenerator(seed: 7)
        let values = (0..<40_000).map { index in index.isMultiple(of: 97) ? nil : Double.random(in: -1...1, using: &generator) }
        let ordered = descends ? Array(values.indices.reversed()) : Array(values.indices)
        let data = ChartData([ChartSeries("Noise", samples: ordered.map { index in .init(Double(index), values[index]) })])
        let marks = data.lineMarks(in: nil, columns: 100)
        #expect(marks.count <= 3 * 4 * 101)
        let kept = Dictionary(grouping: marks.lines + marks.points) { mark in Int(mark.position / 39_999 * 100) }
        Dictionary(grouping: data.observations) { observation in Int(observation.position / 39_999 * 100) }.forEach { column, held in
            expectNoDifference(kept[column]?.map(\.value).minAndMax().map { ends in [ends.min, ends.max] }, held.map(\.value).minAndMax().map { ends in [ends.min, ends.max] })
        }
    }

    @Test(arguments: [
        ("every sample stands alone", samples(stride(from: 0, to: 40_000, by: 1)) { position in position.truncatingRemainder(dividingBy: 2) == 0 ? position : nil }),
        ("no order", samples((0..<40_000).map { index in Double(index * 7_919 % 40_009) }, \.self)), ("one position", samples(repeatElement(3, count: 40_000), \.self)),
        ("a span no number holds", samples([-Double.greatestFiniteMagnitude] + stride(from: 0, to: 40_000, by: 1) + [Double.greatestFiniteMagnitude]) { _ in 1 })
    ]) func hugeSeriesNeverDrawsMoreThanItsColumnsHold(name: String, samples: [ChartSeries<Double>.Sample]) {
        #expect(ChartData([ChartSeries(name, samples: samples)]).lineMarks(in: nil, columns: 50).count <= 3 * 4 * 51)
    }

    @Test func zoomedLineKeepsItsNeighborsOutsideTheView() {
        let data = ChartData([ChartSeries("Ramp", samples: samples(stride(from: 0, to: 1_000, by: 1), \.self))])
        expectNoDifference(data.lineMarks(in: 100...110, columns: 50).lines.map(\.value).minAndMax().map { ends in [ends.min, ends.max] }, [99, 111])
    }

    @Test(arguments: [[], [ChartSeries<Double>.Sample(.nan, 1)], [.init(1, .nan), .init(2, nil)]]) func nothingToDrawIsNoMark(samples: [ChartSeries<Double>.Sample]) {
        let data = ChartData([ChartSeries("Empty", samples: samples)])
        expectNoDifference(data.lineMarks(in: nil, columns: 100).count, 0)
    }

    @Test func highestSampleStaysMarkedWhereOthersReachIt() {
        let values = (0..<4_000).map { index in index.isMultiple(of: 2) ? 100.0 : 0 }
        let data = ChartData([ChartSeries("CPU", samples: values.indices.map { index in .init(Double(index), values[index]) })])
        let marks = data.lineMarks(in: nil, columns: 10, marksExtremes: true)
        expectNoDifference(marks.points.map(\.position), [1, 0])
        expectNoDifference(data.lineMarks(in: 2_000...2_100, columns: 10, marksExtremes: true).points.map(\.position), [])
    }

    // --- [READING]

    @Test(arguments: [(-5.0, 0.0), (0.9, 0), (1.1, 2), (6, 4), (7, 9), (40, 9)]) func pointerReadsTheNearestSample(offset: Double, position: Double) {
        let data = ChartData([ChartSeries("Uneven", samples: samples([9, 0, 2, 4], \.self))])
        expectNoDifference(data.nearest(to: offset - 9), position)
    }

    @Test func guideAfterASampleStandsHalfWayToTheNext() {
        let start = Date.testEpoch
        let days = ChartData([ChartSeries("Days", samples: [4, 0, 1].map { day in .init(start + 86_400 * day, 1) })])
        expectNoDifference(days.boundary(after: start + 86_400), start + 86_400 * 2.5)
        expectNoDifference(days.boundary(after: start + 86_400 * 4), nil)
        expectNoDifference(ChartData([ChartSeries("Teams", samples: [.init("North", 1), .init("South", 2)])]).boundary(after: "South"), "South")
    }

    // --- [SCROLLING]

    @Test func scrollWidthFollowsTheSmallestStepUpToItsLimit() {
        let start = Date.testEpoch
        let days = ChartData([ChartSeries("Days", samples: [0, 1, 30].map { day in .init(start + 86_400 * day, 1) })])
        expectNoDifference(days.scrollWidth(spacing: 8, limit: 100_000), 240)
        let burst = ChartData([ChartSeries("Burst", samples: [0, 1e-6, 86_400 * 365].map { offset in .init(start + offset, 1) })])
        expectNoDifference(burst.scrollWidth(spacing: 8, limit: 100_000), 100_000)
    }

    // --- [APPENDING]

    @Test(arguments: [[[1.0, 2], [3, 5], [4]], [[3], [2, 1]], [[], [1, 1, 2]], [[0, 10], [11, 30]]]) func appendedSamplesReadLikeOnesGivenAtOnce(parts: [[Double]]) {
        var grown = ChartData([ChartSeries("Live", samples: samples(parts[0], \.self))])
        parts.dropFirst().forEach { part in grown.append(samples(part, \.self), to: 0) }
        let whole = ChartData([ChartSeries("Live", samples: samples(parts.joined(), \.self))])
        expectNoDifference(grown.positions, whole.positions)
        expectNoDifference(grown.smallestStep, whole.smallestStep)
        expectNoDifference(grown.lineMarks(in: nil, columns: 100), whole.lineMarks(in: nil, columns: 100))
    }
}
