using System.Numerics;
using CsCheck;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Testing;
using SkiaSharp;
using Wacton.Unicolour.Datasets;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Charts.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ChartTests(ViewFixture ui) : IClassFixture<ViewFixture> {
    private static readonly Key s_pane = new Key.Named("Pane");

    [Fact]
    public void OppositeStacksStartAtZeroAndShareOneUnitOfMagnitude()
        => Gen.Int[1, 40].Select(Gen.Int[1, 40]).Sample((above, below) => {
            Chart chart = new(new Series("First", new Figure.Bars(new Samples(new float[] { above, -below }))),
                new Series("Second", new Figure.Bars(new Samples(new float[] { -below, above })))) { Stacking = Stacking.Normalized };

            ChartDescription description = Assert.Single(Flattened(chart, ui.Context).Choose(static view => view.Accessibility.Chart));

            float total = above + below;
            Figure.Bars first = Assert.IsType<Figure.Bars>(description.Series[0].Figure);
            Figure.Bars second = Assert.IsType<Figure.Bars>(description.Series[1].Figure);
            Expect.Close([above / total, -below / total], first.Values.Items.AsSpan(), 1e-6f);
            Expect.Close([-below / total, above / total], second.Values.Items.AsSpan(), 1e-6f);
            Expect.Close([0f, 0f], second.Floor.Items.AsSpan(), 1e-6f);
        }, iter: 16, threads: 1);

    [Fact]
    public void ChartLegendsCanPairEitherScaleDirectionWithEitherSwatchDirection() {
        Figure.Path line = new([Vector2.Zero, Vector2.One]);
        Chart chart = new(new Series("First", line), new Series("Second", line)) {
            Color = new ColorAxis(PlotPlane.Cartesian.Unit.X, new ColorRamp.Mapped(Colourmaps.Viridis)),
        };
        Assert.Equal((UnitPoint.TopTrailing, PhysicalAxis.Vertical, PhysicalAxis.Horizontal), Assert.Single(chart.Legend.ToSeq()));

        foreach (PhysicalAxis swatches in PhysicalAxis.Items)
            foreach (PhysicalAxis ramp in PhysicalAxis.Items) {
                Chart placed = chart with { Legend = (UnitPoint.TopTrailing, swatches, ramp) };
                Legend legend = Assert.Single(Flattened(placed, ui.Context).OfType<Legend>());
                View.Flex parts = Assert.IsType<View.Flex>(legend.Build(ui.Context));
                View.Plotted scale = Assert.IsType<View.Plotted>(parts.Views[0]);

                Assert.Equal(ramp.Cross, parts.Axis);
                Assert.Equal(ramp, Assert.IsType<PlotPlane.Track>(scale.Plane).Along);
                Assert.Equal(ramp, Assert.Single(scale.Guides).Along);
                Assert.Equal(swatches, Assert.IsType<View.Scroll>(parts.Views[1]).Axis);
            }
    }

    [Fact]
    public void AccessibleAxesSkipUntitledGuidesAndKeepTheFirstTitleOnEachAxis() {
        Chart chart = new(new Series("Reading", new Figure.Path([Vector2.Zero, Vector2.One]))) {
            Plane = PlotPlane.Cartesian.Unit,
            Guides = Some<Seq<AxisGuide>>([
                new(PhysicalAxis.Vertical),
                new(PhysicalAxis.Horizontal) { Title = "Time" },
                new(PhysicalAxis.Vertical) { Edge = Fraction.MinValue, Title = "Temperature" },
                new(PhysicalAxis.Vertical) { Edge = Fraction.MaxValue, Title = "Pressure" },
            ]),
        };

        ChartDescription description = Assert.Single(chart.Build(ui.Context).Accessibility.Chart.ToSeq());

        Assert.Equal([Some("Time"), Some("Temperature")], description.Axes.Map(static axis => axis.Title));
    }

    [Theory]
    [InlineData(1, 0)]
    [InlineData(2, 1)]
    [InlineData(3, 3)]
    public void AClosedMeasurementLabelsEachDistinctEdgeOnce(int vertices, int edges) {
        Seq<Vector2> points = Seq(Vector2.Zero, Vector2.UnitX, Vector2.UnitY).Take(vertices);
        Chart chart = new([]) {
            Plane = PlotPlane.Cartesian.Unit,
            Tools = [new MeasuredPath(new Bound<Seq<Vector2>>(s_pane, "Measure", Some(points), static _ => unitIO)) { Closed = true }],
        };

        Assert.Equal(edges, Flattened(chart, ui.Context).OfType<View.Mark>().Count(static mark => mark.Figure is Figure.Label));
    }

    [Fact]
    public void DraggingAChartHandleCommitsTheEditWithoutPanningTheChart() {
        PlotPlane.Cartesian plane = PlotPlane.Cartesian.Unit;
        PlotPlane fitted = plane with { X = AxisRange.Validated(-1f, 1f).ThrowIfFail() };
        Atom<Seq<Edit<UnitPoint>>> positions = Atom(Seq<Edit<UnitPoint>>());
        Atom<Seq<Edit<PlotPlane>>> navigation = Atom(Seq<Edit<PlotPlane>>());
        Chart chart = new(new Series("Reading", new Figure.Path([Vector2.Zero, Vector2.One]))) {
            Plane = fitted,
            Guides = Some(Seq<AxisGuide>()),
            Tools = [
                new Interaction.Navigate(new Bound<PlotPlane>(new Key.Ordinal(1), "Viewport", Some<PlotPlane>(plane), Observe(navigation)) { Settable = true }),
                new Interaction.Drag<UnitPoint>(new Bound<UnitPoint>(new Key.Ordinal(2), "Point", Some(UnitPoint.Center), Observe(positions)) { Settable = true }, Grips.Point),
            ],
        };

        Assert.Equal(fitted, chart.Fitted.ThrowIfFail());
        ViewRenderer still = chart.Grown().Renderer(ui.Solved, new SKSize(400f, 280f), Tier.Panel).ThrowIfFail();
        SKRect handle = Assert.Single(Assert.Single(still.Panes).Accessibility.Flattened, static node => node.Role == AccessibilityRole.Handle).Frame;
        SKPoint from = new(handle.MidX, handle.MidY);
        SKPoint to = new(from.X + 48f, from.Y);

        still.Send(Dragged(EditPhase.Begin, from), Dragged(EditPhase.Preview, to), Dragged(EditPhase.Commit, to)).Work.Run();

        UnitPoint committed = Assert.Single(positions.Value, static edit => edit.Phase == EditPhase.Commit).Change(UnitPoint.Center).ThrowIfFail();
        Assert.InRange((float)committed.X, 0.6f, 0.7f);
        Assert.Equal(0.5f, (float)committed.Y, tolerance: 1e-5f);
        Assert.Empty(navigation.Value);
    }

    [Fact]
    public void MovingAChartBrushHandleEditsTheBrushAndLeavesTheViewStill() {
        PlotPlane.Cartesian world = PlotPlane.Cartesian.Unit;
        PlotPlane.Cartesian brush = new(AxisRange.Validated(0.25f, 0.75f).ThrowIfFail(), world.Y);
        Atom<Seq<Edit<PlotPlane>>> views = Atom(Seq<Edit<PlotPlane>>());
        Atom<Seq<Edit<PlotPlane>>> brushes = Atom(Seq<Edit<PlotPlane>>());
        Chart chart = new(new Series("Trend", new Figure.Path([Vector2.Zero, Vector2.One]))) {
            Plane = world,
            Guides = Some(Seq<AxisGuide>()),
            Tools = [
                new Interaction.Navigate(new Bound<PlotPlane>(new Key.Ordinal(1), "View", Some<PlotPlane>(world), Observe(views)) { Settable = true }),
                new Brush(new Bound<PlotPlane>(new Key.Ordinal(2), "Brush", Some<PlotPlane>(brush), Observe(brushes)) { Settable = true }),
            ],
        };

        ViewRenderer still = chart.Grown().Renderer(ui.Solved, new SKSize(260f, 180f), Tier.Panel).ThrowIfFail();
        Seq<SKRect> handles = toSeq(Assert.Single(still.Panes).Accessibility.Flattened.Filter(static node => node.Role == AccessibilityRole.Handle)
            .Map(static node => node.Frame).OrderBy(static frame => frame.MidX)).Strict();
        SKPoint target = new((handles[0].MidX + handles[^1].MidX) / 2f, handles[0].MidY);
        still.Send(Dragged(EditPhase.Begin, new SKPoint(handles[0].MidX, handles[0].MidY)), Dragged(EditPhase.Preview, target), Dragged(EditPhase.Commit, target)).Work.Run();

        PlotPlane.Cartesian changed = Assert.IsType<PlotPlane.Cartesian>(Assert.Single(brushes.Value, static edit => edit.Phase == EditPhase.Commit).Change(brush).ThrowIfFail());
        Assert.Equal(0.5f, changed.X.Domain.From, 1e-3f);
        Assert.Equal((0.75f, brush.Y), (changed.X.Domain.To, changed.Y));
        Assert.Empty(views.Value);
    }

    private static InputEvent.Pointer Dragged(EditPhase phase, SKPoint at) => new(phase, at, PointerButton.Primary, 1);
}
