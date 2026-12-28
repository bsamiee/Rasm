using System.Numerics;
using CsCheck;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Testing;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.Charts.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SeriesLayoutTests {
    private static readonly PlotFrame s_frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(200f, 100f));
    private static readonly PlotFrame s_circle = PlotPlane.Polar.Unit.In(SKRect.Create(100f, 100f));

    // --- [HIERARCHIES]

    [Fact]
    public void EachTreemapLeafOwnsItsShareOfTheFrameWithoutOverlap()
        => Gen.Int[1, 100].Array[1, 12].Sample(static weights => {
            Hierarchy root = Hierarchy.Group("Root", toSeq(weights.Select(static (weight, index) =>
                Hierarchy.Leaf($"{index}", weight).ThrowIfFail())));
            PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(20f, 30f, 200f, 100f));
            Seq<Observation> cells = Series.Treemap("Weight", root).Observations(frame).ThrowIfFail();
            SKRect[] leaves = [.. root.Members.Map(member => {
                Figure.Region tile = Plotted<Figure.Region>(Assert.Single(cells, item => item.Key == member.Key));
                AxisRange x = Assert.Single(tile.First.ToSeq());
                AxisRange y = Assert.Single(tile.Second.ToSeq());
                return new SKRect(x.Low, y.Low, x.High, y.High);
            })];

            float total = weights.Sum();
            Assert.All(leaves, (leaf, index) => {
                Assert.Equal(weights[index] / total, leaf.Width * leaf.Height, 1e-5f);
                Assert.True(SKRect.Inflate(SKRect.Create(1f, 1f), 1e-5f, 1e-5f).Contains(leaf));
                Assert.DoesNotContain(leaves.Take(index), other => SKRect.Intersect(leaf, other) is { Width: > 1e-5f, Height: > 1e-5f });
            });
        }, iter: 48);

    [Fact]
    public void ATreeConnectsAnUnbalancedBranchToItsActualParent() {
        Hierarchy leaf = Hierarchy.Leaf("Leaf", 1f).ThrowIfFail();
        Hierarchy root = Hierarchy.Group("Root", leaf, Hierarchy.Group("Branch", leaf));
        (Hierarchy lone, Hierarchy branch) = (root.Members[0], root.Members[1]);
        Hierarchy deep = branch.Members[0];

        (Seq<Observation> links, Seq<Observation> placed) = Series.Tree("Family", root).Observations(s_frame).ThrowIfFail().Partition(static item => item.Joins.IsSome);
        HashMap<Key, Vector2> nodes = toHashMap(placed.Map(static item => (item.Key, Assert.Single(item.At.ToSeq()))));

        Assert.Equal([(root.Key, lone.Key), (root.Key, branch.Key), (branch.Key, deep.Key)], links.Bind(static link => link.Joins.ToSeq()));
        Assert.All(links, link => Assert.Equal(link.Joins.Map(ends => Seq(nodes[ends.From], nodes[ends.To])), Some(Plotted<Figure.Path>(link).Vertices)));
        Assert.True(nodes[root.Key].Y > nodes[branch.Key].Y && nodes[branch.Key].Y > nodes[deep.Key].Y);
    }

    // --- [FLOWS]

    public static TheoryData<string, string, ChartReason> InvalidSankeyLinks
        => new() {
            { "B", "A", ChartReason.Cyclic },
            { "B", "B", ChartReason.Cyclic },
            { "A", "B", ChartReason.Repeated },
        };

    [Theory]
    [MemberData(nameof(InvalidSankeyLinks), DisableDiscoveryEnumeration = true)]
    public void SankeyRefusesCyclesAndRepeatedLinkIdentityForDifferentReasons(string source, string target, ChartReason reason) {
        Seq<Flow> flows = [
            Flow.Validated(new Key.Named("A"), new Key.Named("B"), 10f).ThrowIfFail(),
            Flow.Validated(new Key.Named(source), new Key.Named(target), 5f).ThrowIfFail(),
        ];

        Expect.FailedReason(Series.Sankey("Energy", flows).Observations(s_frame), reason);
    }

    [Fact]
    public void EachBranchKeepsItsShareOfTheFlowAtBothEnds()
        => Gen.Int[1, 30].Array[2, 8].Sample(static weights => {
            Key source = new Key.Named("source");
            Seq<Flow> flows = toSeq(weights.Select((weight, index) => Flow.Validated(source, new Key.Ordinal((uint)index), weight).ThrowIfFail()));

            Seq<Observation> placed = Series.Sankey("Energy", flows, Fraction.Half, Fraction.MinValue).Observations(s_frame).ThrowIfFail();

            float total = weights.Sum();
            Assert.All(flows, flow => {
                Seq<Vector2> path = Plotted<Figure.Path>(Assert.Single(placed, link => link.Key == flow.Key)).Vertices;
                Assert.Equal(flow.Weight / total, float.Abs(path[0].Y - path[3].Y), 1e-5f);
                Assert.Equal(flow.Weight / total, float.Abs(path[1].Y - path[2].Y), 1e-5f);
            });
        }, iter: 48);

    [Fact]
    public void AFlowBackToItsSourceTraversesTheOuterArcOnlyOnce()
        => Gen.Int[1, 15].Sample(static gap => {
            Fraction space = Fraction.Clamped(gap / 16f);
            Key only = new Key.Ordinal(0);
            Seq<Observation> placed = Series.Chord("Trade", [Flow.Validated(only, only, 1f).ThrowIfFail()], gap: space, inner: Fraction.Half)
                .Observations(s_circle).ThrowIfFail();
            Figure.Path loop = Plotted<Figure.Path>(Assert.Single(placed, static item => item.Joins.IsSome));

            Assert.True(loop.Closed);
            Assert.Collection(loop.Vertices.Filter(static point => point.Y is 0.5f),
                static start => Assert.Equal(0f, start.X),
                end => Assert.Equal(1f - (float)space, end.X));
        });

    [Fact]
    public void EachArcConsumesItsShareOfTheCircleLeftAfterBothGaps()
        => Gen.Int[1, 30].Select(Gen.Int[1, 30], Gen.Int[1, 7]).Sample(static (outward, inward, steps) => {
            Seq<Key> groups = [new Key.Ordinal(0), new Key.Ordinal(1)];
            float gap = steps / 16f;
            Seq<Observation> placed = Chorded(groups, [0f, outward], [inward, 0f], gap).ThrowIfFail();

            AxisRange[] arcs = [.. groups.Map(group => Assert.Single(Plotted<Figure.Region>(Assert.Single(placed, item => item.Key == group)).First.ToSeq()))];
            Assert.Equal(gap, arcs[1].Low - arcs[0].High, 1e-6f);
            Assert.Equal(gap, 1f + arcs[0].Low - arcs[1].High, 1e-6f);
            Assert.Equal(inward * arcs[0].Span, outward * arcs[1].Span, 1e-5f);
        });

    [Theory]
    [InlineData(0.5f, 6f)]
    [InlineData(0.125f, -1f)]
    [InlineData(0.125f, float.NaN)]
    public void RibbonsRequireAngularSpaceAndFiniteNonnegativeWeights(float gap, float reverse)
        => Expect.FailedReason(Chorded([new Key.Ordinal(0), new Key.Ordinal(1)], [0f, 2f], [reverse, 0f], gap), ChartReason.Range);

    // --- [CONTOURS]

    [Theory]
    [InlineData(0.2f, 1)]
    [InlineData(-0.2f, 2)]
    public void ContoursConnectDiagonalPeaksOnlyWhenTheSaddleIsAboveThreshold(float valley, int expectedIslands) {
        Seq<Observation> islands = Contoured(2, [1f, valley, valley, 1f]);

        Assert.Equal(expectedIslands, islands.Count);
        Assert.Equal(expectedIslands, islands.Map(static island => island.Key).Distinct().Count());
        Assert.All(islands, static island => {
            Figure.Path boundary = Plotted<Figure.Path>(island);
            Assert.True(boundary.Closed);
            Assert.Empty(boundary.Holes);
        });
    }

    [Fact]
    public void AContourKeepsTheHoleInsideTheIslandItBelongsTo() {
        const int Size = 11;
        Seq<Observation> islands = Contoured(Size, [..
            from y in Enumerable.Range(0, Size)
            from x in Enumerable.Range(0, Size)
            let radius = float.Hypot(x - 5f, y - 5f)
            select radius is >= 1.5f and <= 3.5f || (x, y) is (0, 10) ? 1f : 0f]);

        Assert.Equal(2, islands.Count);
        Figure.Path[] paths = [.. islands.Map(Plotted<Figure.Path>)];
        Figure.Path ring = Assert.Single(paths, static path => path.Holes.Count is 1);
        Assert.Empty(Assert.Single(paths, path => path != ring).Holes);
        Assert.All(Assert.Single(ring.Holes), static boundary => {
            Assert.InRange(boundary.X, 0.25f, 0.75f);
            Assert.InRange(boundary.Y, 0.25f, 0.75f);
        });
    }

    // --- [DISTRIBUTIONS]

    [Fact]
    public void HexbinsCountCoincidentPointsAndOmitUnplaceableSamples() {
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(20f, 30f, 200f, 200f));
        Seq<Vector2> points = [new(0.25f, 0.25f), new(0.25f, 0.25f), new(0.75f, 0.75f), new(0.25f, float.NaN)];

        Seq<Observation> bins = Series.Hexbins("Trees", points, Factor.Validated(15f).ThrowIfFail()).Observations(frame).ThrowIfFail();

        Assert.Equal([1d, 2d], bins.Bind(static bin => bin.Value.ToSeq()).Order());
        Assert.Equal([0, 1, 2], bins.Bind(static bin => bin.Sources).Order());
    }

    [Fact]
    public void DodgingPreservesAlongAxisPositionsAndSeparatesCoincidentMarks() {
        const float Diameter = 12f;
        Axis cross = Axis.Continuous.Validated(AxisRange.Validated(1f, 16f).ThrowIfFail(), Scale.Free with { Curve = new ScaleCurve.Log(2d) }).ThrowIfFail();
        PlotPlane plane = PlotPlane.Mapped.Validated(PlotPlane.Cartesian.Unit.X, cross,
            static point => new Vector2(point.X + 0.75f * float.Log2(point.Y), float.Log2(point.Y)),
            static point => new Vector2(point.X - 0.75f * point.Y, float.Exp2(point.Y)),
            static (_, _) => SKRect.Create(4f, 4f)).ThrowIfFail();
        PlotFrame frame = plane.In(SKRect.Create(200f, 200f));
        Seq<float> values = [0.75f, 0.5f, 0.5f, 0.51f, 0.5f, 0.25f];

        Seq<SKPoint> placed = Dotted(Series.Dodged("Scores", values, Factor.Validated(Diameter / 2f).ThrowIfFail()), frame);

        float middle = cross.Value((float)Fraction.Half);
        Expect.Close(values.Map(value => frame.Point(new Vector2(value, middle)).X).ToArray(), placed.Map(static point => point.X).ToArray(), 1e-4f);
        Assert.All(from i in Enumerable.Range(0, placed.Count)
                   from j in Enumerable.Range(i + 1, placed.Count - i - 1)
                   select SKPoint.Distance(placed[i], placed[j]),
            static distance => Assert.InRange(distance, Diameter - 1e-3f, float.MaxValue));
    }

    [Fact]
    public void JitterStaysWithinTheCrossAxisBandAtAnyFrameHeight()
        => Gen.Int[80, 400].Select(Gen.Int[4, 60], Gen.Int).Sample(static (height, width, seed) => {
            PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(20f, 30f, 200f, height));
            Seq<float> values = [0.75f, 0.25f, 0.5f];
            Seq<SKPoint> At(float band) => Dotted(Series.Jittered("Scores", values, Factor.Validated(band).ThrowIfFail(), seed), frame);
            Seq<SKPoint> placed = At(width);

            Expect.Close([170f, 70f, 120f], placed.Map(static point => point.X).ToArray(), 1e-4f);
            float middle = 30f + height / 2f;
            Assert.All(placed, point => Assert.InRange(point.Y, middle - width / 2f - 1e-4f, middle + width / 2f + 1e-4f));
            Assert.Contains(placed, point => MathF.Abs(point.Y - middle) > 1e-4f);
            Expect.Close(placed.Map(point => (point.Y + middle) / 2f).ToArray(), At(width / 2f).Map(static point => point.Y).ToArray(), 1e-4f);
        });

    // --- [MESHES]

    [Fact]
    public void TriangulationUsesAnInteriorSiteWithoutChangingHullArea() {
        Vector2 inner = new(0.5f, 0.375f);
        Seq<Vector2> sites = [new(0.125f, 0.125f), new(0.875f, 0.125f), new(0.5f, 0.875f), inner, inner];

        Seq<Observation> triangles = Series.Triangulation("Survey", sites).Observations(s_frame).ThrowIfFail();
        Observation hull = Assert.Single(Series.Triangulation("Survey", sites, TriangulationPart.Hull).Observations(s_frame).ThrowIfFail());

        Assert.Equal(3, triangles.Count);
        Assert.All(triangles, triangle => Assert.Contains(Plotted<Figure.Path>(triangle).Vertices, vertex => Vector2.Distance(vertex, inner) <= 1e-6f));
        Assert.Equal(5_625d, triangles.Bind(static triangle => triangle.Value.ToSeq()).Sum(static area => area), tolerance: 1e-3);
        Assert.Equal(Some(5_625d), hull.Value.Map(static area => double.Round(area, 3)));
        Assert.DoesNotContain(Plotted<Figure.Path>(hull).Vertices, vertex => Vector2.Distance(vertex, inner) <= 1e-6f);
    }

    [Fact]
    public void VoronoiClipsTheBisectorToTheFrameAndKeepsTheFirstCoincidentOwner() {
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(20f, 30f, 200f, 100f));
        Seq<Vector2> sites = [new(0.125f, 0.5f), new(0.125f, 0.5f), new(float.NaN, float.NaN), new(0.625f, 0.5f)];

        Seq<Observation> cells = Series.Voronoi("Survey", sites).Observations(frame).ThrowIfFail();
        Observation[] byOwner = [.. cells.OrderBy(static cell => Assert.IsType<Key.Ordinal>(cell.Key).Index)];

        Assert.Equal([new Key.Ordinal(0), new Key.Ordinal(3)], byOwner.Select(static cell => cell.Key));
        Expect.Close([7_500f, 12_500f], byOwner.Select(static cell => (float)Assert.Single(cell.Value.ToSeq())).ToArray(), 1e-3f);
        Vector2[] leftRim = [.. Plotted<Figure.Path>(byOwner[0]).Vertices.OrderBy(static at => at.X).ThenBy(static at => at.Y)];
        Expect.Close([0f, 0f, 0f, 1f, 0.375f, 0f, 0.375f, 1f],
            [.. leftRim.SelectMany(static vertex => new[] { vertex.X, vertex.Y })], 1e-6f);
    }

    // --- [READINGS]

    private static T Plotted<T>(Observation observation) where T : Figure => Assert.IsType<T>(observation.Face.Value);

    private static Seq<SKPoint> Dotted(Series series, PlotFrame frame)
        => frame.Points(Assert.IsType<Figure.Points>(series.In(frame).ThrowIfFail().Value).At);

    private static Fin<Seq<Observation>> Chorded(Seq<Key> groups, float[] first, float[] second, float gap)
        => Flow.Between(groups, Matrix<float>.Build.DenseOfRowArrays(first, second))
            .Bind(flows => Series.Chord("Trade", flows, Some(groups), Fraction.Clamped(gap), Fraction.Half).Observations(s_circle));

    private static Seq<Observation> Contoured(int size, float[] values)
        => Series.Contours("Level", Figure.Field.Validated(size, size, new Samples(values)).ThrowIfFail(), Some<Seq<float>>([0.5f])).Observations(s_frame).ThrowIfFail();
}
