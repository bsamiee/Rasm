using System.Numerics;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TopologyTests {

    // --- [HIERARCHIES]

    [Fact]
    public void TreemapConservesAreaWithoutOverlapAndTreeLinksEveryNode() {
        Hierarchy root = Hierarchy.Group(new Key.Named("root"), [
            Hierarchy.Leaf(new Key.Named("a"), 50f).ThrowIfFail(),
            Hierarchy.Leaf(new Key.Named("b"), 30f).ThrowIfFail(),
            Hierarchy.Leaf(new Key.Named("c"), 20f).ThrowIfFail(),
        ]);
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(0f, 0f, 200f, 100f));
        Seq<Arranged> rects = Hierarchies.Treemap(frame, root).ThrowIfFail();
        Seq<Figure.Region> leaves = rects.Tail.Map(static a => Assert.IsType<Figure.Region>(a.Figure)).Strict();
        Assert.Equal(3, leaves.Count);

        float totalArea = leaves.Sum(static r => MathF.Abs(r.First.IfNone(AxisRange.Unit).Span * r.Second.IfNone(AxisRange.Unit).Span));
        Assert.Equal(1f, totalArea, precision: 3);

        Assert.All(
            from i in Enumerable.Range(0, leaves.Count)
            from j in Enumerable.Range(i + 1, leaves.Count - i - 1)
            select (First: leaves[i], Second: leaves[j]),
            static pair => {
                AxisRange x1 = pair.First.First.IfNone(AxisRange.Unit);
                AxisRange y1 = pair.First.Second.IfNone(AxisRange.Unit);
                AxisRange x2 = pair.Second.First.IfNone(AxisRange.Unit);
                AxisRange y2 = pair.Second.Second.IfNone(AxisRange.Unit);
                bool overlaps = float.Min(x1.High, x2.High) - float.Max(x1.Low, x2.Low) > 1e-4f
                    && float.Min(y1.High, y2.High) - float.Max(y1.Low, y2.Low) > 1e-4f;
                Assert.False(overlaps);
            });

        Network tree = Hierarchies.Tree(frame, root);
        Assert.Equal(4, tree.Nodes.Count);
        Assert.Equal(3, tree.Links.Count);
    }

    // --- [FLOWS]

    [Fact]
    public void SankeyRefusesCyclesAndRepeatedKeysAndChordRefusesCrowdedGaps() {
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(0f, 0f, 200f, 100f));
        Key a = new Key.Named("a");
        Key b = new Key.Named("b");
        Key c = new Key.Named("c");

        Seq<Flow> cyclic = [
            Flow.Validated(new Key.Named("f1"), a, b, 10f).ThrowIfFail(),
            Flow.Validated(new Key.Named("f2"), b, a, 5f).ThrowIfFail(),
        ];
        Expect.FailedReason(Flows.Sankey(frame, cyclic, Fraction.Validated(0.1f).ThrowIfFail(), Fraction.Validated(0.1f).ThrowIfFail()), UIReason.Order);

        Seq<Flow> duplicate = [
            Flow.Validated(new Key.Named("dup"), a, b, 10f).ThrowIfFail(),
            Flow.Validated(new Key.Named("dup"), b, c, 5f).ThrowIfFail(),
        ];
        Expect.FailedReason(Flows.Sankey(frame, duplicate, Fraction.Validated(0.1f).ThrowIfFail(), Fraction.Validated(0.1f).ThrowIfFail()), UIReason.Repeated);

        Seq<Flow> dag = [
            Flow.Validated(new Key.Named("e1"), a, b, 10f).ThrowIfFail(),
            Flow.Validated(new Key.Named("e2"), b, c, 10f).ThrowIfFail(),
        ];
        Network sankey = Flows.Sankey(frame, dag, Fraction.Validated(0.1f).ThrowIfFail(), Fraction.Validated(0.1f).ThrowIfFail()).ThrowIfFail();
        Assert.Equal(3, sankey.Nodes.Count);
        Assert.Equal(2, sankey.Links.Count);

        PlotPlane.Polar polar = new(new Axis.Periodic(AxisRange.Validated(0f, 360f).ThrowIfFail(), 12, 24), Some<Axis>(new Axis.Linear(AxisRange.Unit)));
        Matrix<float> matrix = Matrix<float>.Build.DenseOfRowArrays([0f, 10f, 5f], [4f, 0f, 8f], [2f, 6f, 0f]);
        Network chord = Flows.Chord(polar, [a, b, c], matrix, Fraction.Validated(0.05f).ThrowIfFail(), Fraction.Validated(0.8f).ThrowIfFail()).ThrowIfFail();
        Assert.Equal(3, chord.Nodes.Count);
        Assert.Equal(3, chord.Links.Count);

        Expect.FailedReason(Flows.Chord(polar, [a, b, c], matrix, Fraction.Validated(0.4f).ThrowIfFail(), Fraction.Validated(0.8f).ThrowIfFail()), UIReason.Range);
    }

    // --- [DENSITIES]

    [Fact]
    public void ContoursEmitDisjointIslandsSeparatelyAndNestTrueHolesOnly() {
        const int Size = 11;
        float[] twoPeaks = [..
            from r in Enumerable.Range(0, Size)
            from c in Enumerable.Range(0, Size)
            let d1 = float.Hypot(c - 2.5f, r - 5f)
            let d2 = float.Hypot(c - 8.5f, r - 5f)
            select float.Max(MathF.Exp(-(d1 * d1) / 2f), MathF.Exp(-(d2 * d2) / 2f))];
        Seq<Arranged> islands = Densities.Contours(PlotPlane.Cartesian.Unit, new Figure.Field(Size, Size, new Samples(twoPeaks)), [0.5f]);
        Assert.Equal(2, islands.Count);
        Assert.Equal(2, toHashSet(islands.Map(static a => a.Key)).Count);
        Assert.True(islands.ForAll(static a => a.Figure is Figure.Path { Holes.IsEmpty: true }));

        Assert.All(Seq((Valley: 0.2f, Islands: 1), (Valley: -0.2f, Islands: 2)), static saddle =>
            Assert.Equal(saddle.Islands, Densities.Contours(PlotPlane.Cartesian.Unit,
                new Figure.Field(2, 2, new Samples(new[] { 1f, saddle.Valley, saddle.Valley, 1f })), [0.5f]).Count));

        float[] volcano = [..
            from r in Enumerable.Range(0, Size)
            from c in Enumerable.Range(0, Size)
            let dist = float.Hypot(c - 5f, r - 5f)
            select dist is >= 1.5f and <= 3.5f ? 1f : 0f];
        Seq<Arranged> donut = Densities.Contours(PlotPlane.Cartesian.Unit, new Figure.Field(Size, Size, new Samples(volcano)), [0.5f]);
        Arranged ring = Assert.Single(donut);
        Figure.Path donutPath = Assert.IsType<Figure.Path>(ring.Figure);
        Assert.Single(donutPath.Holes);
    }

    [Fact]
    public void HexbinsConservePointCountDodgedKeepsSeparationAndMeshesCoverSites() {
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(0f, 0f, 200f, 200f));
        Seq<Vector2> points = toSeq(Range(0, 25)).Map(static i => new Vector2(i % 5 * 0.2f + 0.1f, i / 5 * 0.2f + 0.1f)).Strict();

        Seq<Arranged> bins = Densities.Hexbins(frame, points, Factor.Validated(15f).ThrowIfFail());
        Assert.Equal(points.Count, (int)bins.Sum(static b => b.Weight));

        Factor radius = Factor.Validated(6f).ThrowIfFail();
        Figure.Points dodged = Distributions.Dodged(frame, PhysicalAxis.Horizontal, [0.5f, 0.5f, 0.51f, 0.52f, 0.52f, 0.8f], radius);
        Seq<SKPoint> placed = frame.Points(dodged.At);
        Assert.All(
            from i in Enumerable.Range(0, placed.Count)
            from j in Enumerable.Range(i + 1, placed.Count - i - 1)
            select SKPoint.Distance(placed[i], placed[j]),
            distance => Assert.True(distance >= 2f * (float)radius - 0.1f));

        Seq<Vector2> sites = [new(0.1f, 0.1f), new(0.9f, 0.1f), new(0.5f, 0.9f), new(0.5f, 0.4f)];
        Network mesh = Meshes.Triangulated(frame, sites);
        Assert.NotEmpty(mesh.Nodes);
        Assert.True(mesh.Hull.IsSome);

        Seq<Arranged> voronoi = Meshes.Voronoi(frame, sites);
        Assert.Equal(sites.Count, voronoi.Count);
    }
}
