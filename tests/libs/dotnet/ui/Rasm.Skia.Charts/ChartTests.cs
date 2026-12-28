using System.Numerics;
using CsCheck;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Testing;
using SkiaSharp;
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

            ChartDescription description = Assert.Single(Flattened(chart, ui.Context).Choose(static view => view.Spoken.Chart));

            float total = above + below;
            Figure.Bars first = Assert.IsType<Figure.Bars>(description.Series[0].Figure);
            Figure.Bars second = Assert.IsType<Figure.Bars>(description.Series[1].Figure);
            Expect.Close([above / total, -below / total], first.Values.Values.Span, 1e-6f);
            Expect.Close([-below / total, above / total], second.Values.Values.Span, 1e-6f);
            Expect.Close([0f, 0f], Assert.IsType<Floor.Lower>(second.Floor).Samples.Values.Span, 1e-6f);
        }, iter: 16, threads: 1);

    [Fact]
    public void AChartRefusesTwoSeriesThatShareAKey()
        => Expect.FailedReason(new Chart(Series.Line("Reading", 1, 2), Series.Line("Reading", 3, 4)).Fitted, ChartReason.Repeated);

    [Fact]
    public void AccessibleAxesSkipUntitledGuidesAndKeepTheFirstTitleOnEachAxis() {
        Chart chart = new(new Series("Reading", new Figure.Path([Vector2.Zero, Vector2.One]))) {
            Plane = PlotPlane.Cartesian.Unit,
            Guides = Some<Seq<Guide>>([
                new(PhysicalAxis.Vertical),
                new(PhysicalAxis.Horizontal) { Title = "Time" },
                new(PhysicalAxis.Vertical) { Edge = Fraction.MinValue, Title = "Temperature" },
                new(PhysicalAxis.Vertical) { Edge = Fraction.MaxValue, Title = "Pressure" },
            ]),
        };

        ChartDescription description = Assert.Single(chart.Drawn(ui.Context).Spoken.Chart.ToSeq());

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
            Tools = [new Measurement(new Bound<Seq<Vector2>>(s_pane, "Measure", Some(points), static _ => unitIO)) { Closed = true }],
        };

        Assert.Equal(edges, Flattened(chart, ui.Context).OfType<View.Mark>().Count(static mark => mark.Figure is Figure.Label));
    }

    [Fact]
    public void DraggingAChartHandleCommitsTheEditWithoutPanningTheChart() {
        PlotPlane.Cartesian plane = PlotPlane.Cartesian.Unit;
        PlotPlane.Cartesian fitted = plane with { X = AxisRange.Validated(-1f, 1f).ThrowIfFail() };
        Atom<Seq<Edit<UnitPoint>>> positions = Atom(Seq<Edit<UnitPoint>>());
        Atom<Seq<Edit<PlotPlane>>> navigation = Atom(Seq<Edit<PlotPlane>>());
        Chart chart = new(new Series("Reading", new Figure.Path([Vector2.Zero, Vector2.One]))) {
            Plane = fitted,
            Guides = Some(Seq<Guide>()),
            Tools = [
                new Interaction.Navigate(new Bound<PlotPlane>(new Key.Ordinal(1), "Viewport", Some<PlotPlane>(plane), Observe(navigation)) { Settable = true }),
                new Interaction.Drag<UnitPoint>(new Bound<UnitPoint>(new Key.Ordinal(2), "Point", Some(UnitPoint.Center), Observe(positions)) { Settable = true }, Grips.Point),
            ],
        };

        Assert.Equal(fitted, chart.Fitted.ThrowIfFail());
        Assert.Equal(plane, Assert.IsType<View.Plotted>(chart.Drawn(ui.Context)).Plane);

        Mount mounted = Mount.Over(new Stage(SKRect.Create(400f, 280f), 1f), ui.Solved, ui.Host.Fonts)
            .Show([new PaneContent(s_pane, new Place.Floating(UnitPoint.Start), Tier.Panel, chart.Grown()) { Width = Sizing.Fill }], Duration.Zero).ThrowIfFail().Next;
        SKRect handle = Assert.Single(mounted.Spoken[s_pane].Flattened, static node => node.Role == AccessRole.Handle).Frame;
        SKPoint from = new(handle.MidX, handle.MidY);
        SKPoint to = new(from.X + 48f, from.Y);

        _ = Seq((EditPhase.Begin, from, 0), (EditPhase.Preview, to, 30), (EditPhase.Commit, to, 60)).Fold(mounted, static (current, step) => {
            (EditPhase phase, SKPoint at, int time) = step;
            (Mount next, Dispatch output) = current.Receive(s_pane, new InputEvent.Pointer(phase, at, PointerButton.Primary, 1), Duration.FromMilliseconds(time));
            output.Effects.Iter(static effect => effect.Run());
            return next;
        });

        UnitPoint committed = Assert.Single(positions.Value, static edit => edit.Phase == EditPhase.Commit).Change(UnitPoint.Center).ThrowIfFail();
        Assert.InRange((float)committed.X, 0.6f, 0.7f);
        Assert.Equal(0.5f, (float)committed.Y, tolerance: 1e-5f);
        Assert.Empty(navigation.Value);
    }
}
