using System.Numerics;
using CsCheck;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Testing;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Plotting;
using SkiaSharp;
using Xunit;

namespace Rasm.Presentation.Tests.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TopologyTests {

    // --- [HIERARCHIES]

    [Fact]
    public void EachTreemapLeafOwnsItsShareOfTheFrameWithoutOverlap()
        => Gen.Int[1, 100].Array[1, 12].Sample(static weights => {
            Hierarchy root = Hierarchy.Group(new Key.Named("root"), toSeq(weights.Select(static (weight, index) =>
                Hierarchy.Leaf(new Key.Ordinal((uint)index), weight).ThrowIfFail())));
            PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(20f, 30f, 200f, 100f));
            Seq<Arranged> arranged = Hierarchies.Treemap(frame, root).ThrowIfFail();
            SKRect[] leaves = [.. root.Members.Map(member => {
                Figure.Region tile = Assert.IsType<Figure.Region>(Assert.Single(arranged, item => item.Key == member.Key).Figure);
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
        Key rootKey = new Key.Ordinal(0);
        Key lone = new Key.Ordinal(1);
        Key branch = new Key.Ordinal(2);
        Key deep = new Key.Ordinal(3);
        Hierarchy root = Hierarchy.Group(rootKey, [
            Hierarchy.Leaf(lone, 1f).ThrowIfFail(),
            Hierarchy.Group(branch, [Hierarchy.Leaf(deep, 1f).ThrowIfFail()]),
        ]);
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(200f, 100f));

        Network tree = Hierarchies.Tree(frame, root);
        HashMap<Key, Vector2> nodes = toHashMap(tree.Nodes.Map(static item => (item.Key, item.At)));
        HashMap<Key, Key> parents = HashMap((lone, rootKey), (branch, rootKey), (deep, branch));

        Assert.Equal(parents.Count, tree.Links.Count);
        Assert.All(tree.Links, link => Assert.Equal([nodes[parents[link.Key]], nodes[link.Key]], Assert.IsType<Figure.Path>(link.Figure).Vertices));
        Assert.True(nodes[rootKey].Y > nodes[branch].Y && nodes[branch].Y > nodes[deep].Y);
    }

    // --- [FLOWS]

    public static TheoryData<uint, uint, PresentationReason> InvalidSankeyLinks
        => new() {
            { 2u, 0u, PresentationReason.Order },
            { 1u, 2u, PresentationReason.Repeated },
        };

    [Theory]
    [MemberData(nameof(InvalidSankeyLinks), DisableDiscoveryEnumeration = true)]
    public void SankeyRefusesCyclesAndRepeatedLinkIdentityForDifferentReasons(uint secondId, uint secondTarget, PresentationReason reason) {
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(200f, 100f));
        Key middle = new Key.Ordinal(1);
        Seq<Flow> flows = [
            Flow.Validated(new Key.Ordinal(1), new Key.Ordinal(0), middle, 10f).ThrowIfFail(),
            Flow.Validated(new Key.Ordinal(secondId), middle, new Key.Ordinal(secondTarget), 5f).ThrowIfFail(),
        ];

        Expect.FailedReason(Flows.Sankey(frame, flows, Fraction.Half, Fraction.MinValue), reason);
    }

    [Fact]
    public void EachBranchKeepsItsShareOfTheFlowAtBothEnds()
        => Gen.Int[1, 30].Array[2, 8].Sample(static weights => {
            PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(200f, 100f));
            Key source = new Key.Named("source");
            Seq<Flow> flows = toSeq(weights.Select((weight, index) => {
                Key outlet = new Key.Ordinal((uint)index);
                return Flow.Validated(outlet, source, outlet, weight).ThrowIfFail();
            }));

            Network network = Flows.Sankey(frame, flows, Fraction.Half, Fraction.MinValue).ThrowIfFail();

            float total = weights.Sum();
            Assert.All(flows, flow => {
                Seq<Vector2> path = Assert.IsType<Figure.Path>(Assert.Single(network.Links, link => link.Key == flow.Key).Figure).Vertices;
                Assert.Equal(flow.Weight / total, float.Abs(path[0].Y - path[3].Y), 1e-5f);
                Assert.Equal(flow.Weight / total, float.Abs(path[1].Y - path[2].Y), 1e-5f);
            });
        }, iter: 48);

    [Fact]
    public void AFlowBackToItsSourceTraversesTheOuterArcOnlyOnce()
        => Gen.Int[1, 15].Sample(static gap => {
            Fraction space = Fraction.Clamped(gap / 16f);
            Network chord = Flows.Chord(PlotPlane.Polar.Unit, [new Key.Ordinal(0)], Matrix<float>.Build.Dense(1, 1, 1f),
                space, Fraction.Half).ThrowIfFail();
            Figure.Path loop = Assert.IsType<Figure.Path>(Assert.Single(chord.Links).Figure);

            Assert.True(loop.Closed);
            Assert.Collection(loop.Vertices.Filter(static point => point.Y is 0.5f),
                static start => Assert.Equal(0f, start.X),
                end => Assert.Equal(1f - (float)space, end.X));
        });

    [Fact]
    public void EachArcConsumesItsShareOfTheCircleLeftAfterBothGaps()
        => Gen.Int[1, 30].Select(Gen.Int[1, 30], Gen.Int[1, 7]).Sample(static (outward, inward, steps) => {
            Key[] groups = [new Key.Ordinal(0), new Key.Ordinal(1)];
            Matrix<float> weights = Matrix<float>.Build.DenseOfRowArrays([0f, outward], [inward, 0f]);
            float gap = steps / 16f;
            Network chord = Flows.Chord(PlotPlane.Polar.Unit, toSeq(groups), weights, Fraction.Clamped(gap), Fraction.Half).ThrowIfFail();

            AxisRange[] arcs = [.. groups.Select(group => Assert.Single(Assert.IsType<Figure.Region>(
                Assert.Single(chord.Nodes, node => node.Key == group).Figure).First.ToSeq()))];
            Assert.Equal(gap, arcs[1].Low - arcs[0].High, 1e-6f);
            Assert.Equal(gap, 1f + arcs[0].Low - arcs[1].High, 1e-6f);
            Assert.Equal(inward * arcs[0].Span, outward * arcs[1].Span, 1e-5f);
        });

    [Theory]
    [InlineData(0.5f, 6f)]
    [InlineData(0.125f, -1f)]
    [InlineData(0.125f, float.NaN)]
    public void RibbonsRequireAngularSpaceAndFiniteNonnegativeWeights(float gap, float reverse) {
        Matrix<float> weights = Matrix<float>.Build.DenseOfRowArrays([0f, 2f], [reverse, 0f]);

        Expect.FailedReason(Flows.Chord(PlotPlane.Polar.Unit, [new Key.Ordinal(0), new Key.Ordinal(1)], weights,
            Fraction.Validated(gap).ThrowIfFail(), Fraction.Half), PresentationReason.Range);
    }

    // --- [CONTOURS]

    [Theory]
    [InlineData(0.2f, 1)]
    [InlineData(-0.2f, 2)]
    public void ContoursConnectDiagonalPeaksOnlyWhenTheSaddleIsAboveThreshold(float valley, int expectedIslands) {
        Figure.Field field = Figure.Field.Validated(2, 2, new Samples(new[] { 1f, valley, valley, 1f })).ThrowIfFail();

        Seq<Arranged> islands = Densities.Contours(PlotPlane.Cartesian.Unit, field, [0.5f]);

        Assert.Equal(expectedIslands, islands.Count);
        Assert.Equal(expectedIslands, islands.Map(static island => island.Key).Distinct().Count());
        Assert.All(islands, static island => {
            Figure.Path boundary = Assert.IsType<Figure.Path>(island.Figure);
            Assert.True(boundary.Closed);
            Assert.Empty(boundary.Holes);
        });
    }

    [Fact]
    public void AContourKeepsTheHoleInsideTheIslandItBelongsTo() {
        const int Size = 11;
        float[] field = [..
            from y in Enumerable.Range(0, Size)
            from x in Enumerable.Range(0, Size)
            let radius = float.Hypot(x - 5f, y - 5f)
            select radius is >= 1.5f and <= 3.5f || (x, y) is (0, 10) ? 1f : 0f];

        Seq<Arranged> islands = Densities.Contours(PlotPlane.Cartesian.Unit, Figure.Field.Validated(Size, Size, new Samples(field)).ThrowIfFail(), [0.5f]);

        Assert.Equal(2, islands.Count);
        Figure.Path[] paths = [.. islands.Map(static island => Assert.IsType<Figure.Path>(island.Figure))];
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

        Seq<Arranged> bins = Densities.Hexbins(frame, points, Factor.Validated(15f).ThrowIfFail());

        Assert.Equal([1f, 2f], bins.Map(static bin => bin.Weight).Order());
    }

    [Fact]
    public void DodgingPreservesAlongAxisPositionsAndSeparatesCoincidentMarks() {
        const float Diameter = 12f;
        Axis cross = Axis.Log.Validated(AxisRange.Validated(1f, 16f).ThrowIfFail(), 2f).ThrowIfFail();
        PlotPlane plane = PlotPlane.Mapped.Validated(PlotPlane.Cartesian.Unit.X, cross,
            static point => new Vector2(point.X + 0.75f * float.Log2(point.Y), float.Log2(point.Y)),
            static point => new Vector2(point.X - 0.75f * point.Y, float.Exp2(point.Y)),
            static (_, _) => SKRect.Create(4f, 4f)).ThrowIfFail();
        PlotFrame frame = plane.In(SKRect.Create(200f, 200f));
        Seq<float> values = [0.75f, 0.5f, 0.5f, 0.51f, 0.5f, 0.25f];

        Seq<SKPoint> placed = frame.Points(Distributions.Dodged(frame, PhysicalAxis.Horizontal, values, Factor.Validated(Diameter / 2f).ThrowIfFail()).At);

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
            Seq<SKPoint> At(float band) => frame.Points(Distributions.Jittered(frame, PhysicalAxis.Horizontal, values, Factor.Validated(band).ThrowIfFail(), seed).At);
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
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(200f, 100f));
        Vector2 inner = new(0.5f, 0.375f);
        Seq<Vector2> sites = [new(0.125f, 0.125f), new(0.875f, 0.125f), new(0.5f, 0.875f), inner, inner];

        Network mesh = Meshes.Triangulated(frame, sites);

        Assert.Equal(3, mesh.Nodes.Count);
        Assert.All(mesh.Nodes, node => Assert.Contains(Assert.IsType<Figure.Path>(node.Figure).Vertices,
            vertex => Vector2.Distance(vertex, inner) <= 1e-6f));
        Assert.Equal(5_625f, mesh.Nodes.Sum(static triangle => triangle.Weight), tolerance: 1e-3f);
        Assert.DoesNotContain(Assert.Single(mesh.Hull.ToSeq()).Vertices, vertex => Vector2.Distance(vertex, inner) <= 1e-6f);
    }

    [Fact]
    public void VoronoiClipsTheBisectorToTheFrameAndKeepsTheFirstCoincidentOwner() {
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(20f, 30f, 200f, 100f));
        Seq<Vector2> sites = [new(0.125f, 0.5f), new(0.125f, 0.5f), new(float.NaN, float.NaN), new(0.625f, 0.5f)];

        Seq<Arranged> cells = Meshes.Voronoi(frame, sites);
        Arranged[] byOwner = [.. cells.OrderBy(static cell => Assert.IsType<Key.Ordinal>(cell.Key).Index)];

        Assert.Equal([new Key.Ordinal(0), new Key.Ordinal(3)], byOwner.Select(static cell => cell.Key));
        Expect.Close([7_500f, 12_500f], byOwner.Select(static cell => cell.Weight).ToArray(), 1e-3f);
        Vector2[] leftRim = [.. Assert.IsType<Figure.Path>(byOwner[0].Figure).Vertices.OrderBy(static at => at.X).ThenBy(static at => at.Y)];
        Expect.Close([0f, 0f, 0f, 1f, 0.375f, 0f, 0.375f, 1f],
            [.. leftRim.SelectMany(static vertex => new[] { vertex.X, vertex.Y })], 1e-6f);
    }
}
