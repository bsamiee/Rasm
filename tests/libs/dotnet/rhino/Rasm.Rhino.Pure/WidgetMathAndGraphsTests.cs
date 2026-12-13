using CsCheck;
using QuikGraph;
using QuikGraph.Algorithms.Condensation;
using Rasm.Rhino.Blocks;
using Rasm.Rhino.Document.Tables;
using Rasm.Rhino.UI.Numeric;
using Rasm.Rhino.Widgets;
using Rasm.Testing;
using Rhino.DocObjects;
using Xunit;
using Scalar = Rasm.Rhino.Widgets.Scalar;

namespace Rasm.Rhino.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class WidgetMathAndGraphsTests {

    // --- [DISPLAY_BUFFER]

    [Fact]
    public void DisplayPoolCommitsFilledRowsAndClearsAbandonedStorage() {
        using Pool<double> values = new(default);
        Assert.Equal(0u, values.Add(4d));
        Assert.Throws<InvalidOperationException>(() => values.Add(2, static (sample, target) => {
            target[0] = sample;
            throw new InvalidOperationException();
        }, 7d));

        values.Reserve(2);
        values.Add(2, static (sample, target) => target[0] = sample, 3d);
        values.Add(Seq(4d, 5d), static sample => sample * 2d);
        Assert.Equal([4d, 0d, 0d, 3d, 0d, 8d, 10d], values.Rows.ToArray());
    }

    // --- [NUMBER_SCALE_AND_RANGE]

    [Fact]
    public void NumberScaleLinearAndLogarithmicInvertExactlyAcrossDomain() {
        NumberRange linear = new(-50d, 150d);
        NumberRange log = new(0.1d, 1000d) { Scale = NumberScale.Logarithmic };
        Assert.Equal(50d, NumberScale.Linear.Value(linear, 0.5d), precision: 12);
        Assert.Equal(10d, NumberScale.Logarithmic.Value(log, 0.5d), precision: 12);

        Gen.Double[0.0, 1.0].Sample(fraction => {
            double linValue = NumberScale.Linear.Value(linear, fraction);
            Assert.Equal(fraction, NumberScale.Linear.Fraction(linear, linValue), precision: 12);

            double logValue = NumberScale.Logarithmic.Value(log, fraction);
            Assert.Equal(fraction, NumberScale.Logarithmic.Fraction(log, logValue), precision: 12);
        });
    }

    [Fact]
    public void NumberRangeClampsStepsAndSnapsWithOriginAndDefaultDivisions() {
        NumberRange stepped = new(0d, 10d) { Step = Some(0.5d), Origin = Some(0.25d) };
        Assert.Equal(0d, stepped.Clamped(-3d));
        Assert.Equal(10d, stepped.Clamped(40d));
        Assert.Equal(3.5d, stepped.Stepped(2d, 3d), precision: 12);
        Assert.Equal(10d, stepped.Stepped(9d, 5d), precision: 12);
        Assert.Equal(1.25d, stepped.Snapped(1.3d), precision: 12);
        Assert.Equal(1.75d, stepped.Snapped(1.6d), precision: 12);

        NumberRange continuous = new(0d, 100d);
        Assert.Equal(13d, continuous.Stepped(10d, 3d), precision: 12);
        Assert.Equal(42d, continuous.Snapped(42.4d), precision: 12);
    }

    // --- [GRADUATION]

    [Fact]
    public void GraduationSeriesAreStrictlyMonotonicWithPositiveDivisions() {
        Seq<Graduation> numbers = Graduation.Number(decimals: 2, span: 100d, new ValueFormat.Length());
        Assert.NotEmpty(numbers);
        Assert.Equal(0.01d, numbers[0].Step, precision: 12);
        Assert.True(numbers[^1].Step >= 100d);
        AssertMonotonic(numbers);

        Assert.All(Enum.GetValues<DimensionStyle.AngleDisplayFormat>(), static format => {
            AssertMonotonic(Graduation.Angular(format));
            Seq<Graduation> compass = Graduation.Compass(format);
            AssertMonotonic(compass);
            ValueFormat.Item cardinal = Assert.IsType<ValueFormat.Item>(compass[^1].Format);
            Assert.Equal(Math.PI / 4d, compass[^1].Step, precision: 12);
            Assert.Equal(["N", "NE", "E", "SE", "S", "SW", "W", "NW"], cardinal.Labels);
        });

        AssertMonotonic(Graduation.Time());
    }

    private static void AssertMonotonic(Seq<Graduation> series) {
        Assert.NotEmpty(series);
        Assert.All(series, static row => {
            Assert.True(double.IsFinite(row.Step) && row.Step > 0d);
            Assert.True(row.Divisions >= 1);
        });
        Assert.All(series.Zip(series.Tail), static pair => Assert.True(pair.Second.Step > pair.First.Step));
    }

    // --- [WIDGET_STYLE_MONOID]

    [Fact]
    public void WidgetStyleAndStyleSheetSatisfyMonoidIdentityAssociativityAndRightBiasMerge() {
        WidgetStyle a = new() { Opacity = Some<Scalar>(0.5d), Gap = 4d, States = HashMap((WidgetStyleState.Hover, new WidgetStyle { WidthFactor = 1.2d })) };
        WidgetStyle b = new() { Opacity = Some<Scalar>(0.8d), Tracking = 1.5d, States = HashMap((WidgetStyleState.Hover, new WidgetStyle { HaloWidth = 2d })) };
        WidgetStyle c = new() { Gap = 8d, Uppercase = true };

        Assert.Equal(a, WidgetStyle.Empty.Combine(a));
        Assert.Equal(a, a.Combine(WidgetStyle.Empty));
        WidgetStyle ab = a.Combine(b);
        Assert.Equal(Some<Scalar>(0.8d), ab.Opacity);
        Assert.Equal(Some(4d), ab.Gap);
        Assert.Equal(Some(1.2d), ab.States[WidgetStyleState.Hover].WidthFactor);
        Assert.Equal(Some(2d), ab.States[WidgetStyleState.Hover].HaloWidth);
        Assert.Equal(ab.Combine(c), a.Combine(b.Combine(c)));

        WidgetStyleSheet s1 = new(HashMap(((WidgetRole.Handle, Option<uint>.None), a)));
        WidgetStyleSheet s2 = new(HashMap(((WidgetRole.Handle, Option<uint>.None), b)));
        WidgetStyleSheet s3 = new(HashMap(((WidgetRole.Line, Option<uint>.None), c)));

        Assert.Equal(s1, WidgetStyleSheet.Empty.Combine(s1));
        Assert.Equal(s1, s1.Combine(WidgetStyleSheet.Empty));
        Assert.Equal(s1.Combine(s2).Combine(s3), s1.Combine(s2.Combine(s3)));
    }

    // --- [GRAPHS_AND_ROWS_PLAN]

    [Fact]
    public async Task GraphsCondensationSourceFirstCyclesAndReachedHandleAcyclicAndCyclicInputs() {
        AdjacencyGraph<string, SEquatableEdge<string>> dag = new();
        _ = dag.AddVerticesAndEdgeRange([
            new SEquatableEdge<string>("a", "b"),
            new SEquatableEdge<string>("b", "c"),
            new SEquatableEdge<string>("a", "c"),
        ]);
        IMutableBidirectionalGraph<AdjacencyGraph<string, SEquatableEdge<string>>, CondensedEdge<string, SEquatableEdge<string>, AdjacencyGraph<string, SEquatableEdge<string>>>> dagCondensed = dag.Condensed;
        Assert.Empty(dagCondensed.Cycles);
        Seq<string> ordered = dagCondensed.SourceFirst.ThrowIfFail();
        Assert.True(ordered.AsSpan().IndexOf("a") < ordered.AsSpan().IndexOf("b"));
        Assert.True(ordered.AsSpan().IndexOf("b") < ordered.AsSpan().IndexOf("c"));

        AdjacencyGraph<string, SEquatableEdge<string>> cyclic = new();
        _ = cyclic.AddVerticesAndEdgeRange([
            new SEquatableEdge<string>("x", "y"),
            new SEquatableEdge<string>("y", "x"),
            new SEquatableEdge<string>("z", "x"),
        ]);
        IMutableBidirectionalGraph<AdjacencyGraph<string, SEquatableEdge<string>>, CondensedEdge<string, SEquatableEdge<string>, AdjacencyGraph<string, SEquatableEdge<string>>>> cyclicCondensed = cyclic.Condensed;
        Seq<string> cycle = Assert.Single(cyclicCondensed.Cycles);
        Assert.Equal(Set("x", "y"), toSet(cycle));
        _ = Expect.FailedReason(cyclicCondensed.SourceFirst, RhinoReason.Repeated);

        HashMap<string, Seq<string>> adj = HashMap(
            ("root", Seq("ok", "missing")),
            ("ok", Seq("leaf")),
            ("leaf", Seq<string>()));
        (ArrayBidirectionalGraph<string, SEquatableEdge<string>> reached, HashMap<string, Fin<Seq<SEquatableEdge<string>>>> readings) = await Graphs.Reached(
            "root",
            vertex => adj.Find(vertex).Match(
                Some: neighbors => IO.pure(neighbors.Map(target => new SEquatableEdge<string>(vertex, target)).Strict()),
                None: () => IO.fail<Seq<SEquatableEdge<string>>>(Fault.Of(RhinoReason.Missing, vertex))),
            identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(Set("root", "ok", "missing", "leaf"), toSet(reached.Vertices));
        Assert.Equal(
            HashSet(new SEquatableEdge<string>("root", "ok"), new SEquatableEdge<string>("root", "missing"), new SEquatableEdge<string>("ok", "leaf")),
            toHashSet(reached.Edges));
        Assert.True(readings["ok"].IsSucc);
        Assert.True(readings["leaf"].IsSucc);
        _ = Expect.FailedReason(readings["missing"], RhinoReason.Missing);
    }

    [Fact]
    public void RowsPlanClassifiesCreateChangeRemoveAndRejectsDuplicatesOrUnsupportedPurge() {
        Seq<string> existing = ["keep", "drop"];
        Seq<string> wanted = ["keep", "add"];

        Seq<RowPlan<string, string>> kept = Rows.Plan(existing, wanted, identity, identity, StringComparer.OrdinalIgnoreCase, Prune.Keep).ThrowIfFail();
        Assert.Equal(2, kept.Count);
        RowPlan<string, string>.Change change = Assert.IsType<RowPlan<string, string>.Change>(kept[0]);
        Assert.Equal(("keep", "keep"), (change.Row, change.Spec));
        RowPlan<string, string>.Create create = Assert.IsType<RowPlan<string, string>.Create>(kept[1]);
        Assert.Equal("add", create.Spec);

        Seq<RowPlan<string, string>> deleted = Rows.Plan(existing, wanted, identity, identity, StringComparer.OrdinalIgnoreCase, Prune.Delete).ThrowIfFail();
        Assert.Equal(3, deleted.Count);
        RowPlan<string, string>.Remove removed = Assert.IsType<RowPlan<string, string>.Remove>(deleted[2]);
        Assert.Equal("drop", removed.Row);

        _ = Expect.FailedReason(Rows.Plan(existing, ["dup", "DUP"], identity, identity, StringComparer.OrdinalIgnoreCase, Prune.Keep), RhinoReason.Repeated);
        _ = Expect.FailedReason(Rows.Plan(existing, wanted, identity, identity, StringComparer.OrdinalIgnoreCase, Prune.Purge), RhinoReason.Unsupported);
    }
}
