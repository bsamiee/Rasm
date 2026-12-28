using System.Numerics;
using CsCheck;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Fields;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SliderTests(RasterFixture ui) {
    private static Bound<T> Measured<T>(T value, Scale scale) where T : notnull
        => new(new Key.Named("bar"), "Bar", Some(value), static _ => unitIO) { Domain = new Domain<T>.Measured(scale), Settable = true };

    private static Interaction.Drag<T> Dragged<T>(Slider<T> bar, BuildContext context) where T : notnull
        => Flattened(bar, context).Choose(static view => view.Behavior.Interaction).OfType<Interaction.Drag<T>>().First();

    private static T Moved<T>(Interaction.Drag<T> drag, T value, uint thumb, float share) where T : notnull
        => drag.Grips.Moved(value, [new Grip(new Key.Ordinal(thumb), new Vector2(share, 0.5f))], KeyModifiers.None).Value;

    private Seq<View> Shown(View view) => ui.Open(view, new SKSize(240f, 160f)).Laid.Trees[Pane].Layout.Preorder.Map(static node => node.View).Strict();

    // --- [STYLE]

    [Fact]
    public void ScaleMarksTickAcrossTheBandOfTheTrackAndNotTheWholeBox() {
        Scale scale = new Scale(new Notation.Number(1)).Within(0d, 8d) with { Landmarks = [new Landmark(2d, "2"), new Landmark(6d, "6")] };
        View bar = new Slider<double>(Measured(4d, scale)).Styled(new SliderStyle { Band = AxisRange.Validated(0.3f, 0.7f).ToOption() });

        Seq<Seq<Vector2>> ticks = Shown(bar).Filter(static view => view is View.Mark { Style.Role.IsSome: true } && view.Style.Role == Some(StyleRole.Grid))
            .Choose(static view => view is View.Mark { Figure: Figure.Path { Vertices: var points } } ? Some(points) : None).Strict();

        Assert.Equal<Vector2>([new(0.25f, 0.3f), new(0.25f, 0.7f), new(0.75f, 0.3f), new(0.75f, 0.7f)], ticks.Flatten());
    }

    [Theory]
    [InlineData(0d, new float[] { })]
    [InlineData(6d, new[] { 0f, 0.75f })]
    public void AFillReachesFromTheOriginToTheValueAndIsGoneAtTheOrigin(double value, float[] ends) {
        Slider<double> bar = new(Measured(value, new Scale(new Notation.Number(1)).Within(0d, 8d)));

        Assert.Equal<float>(ends, Flattened(bar, ui.Context).Choose(static view => view is View.Mark { Figure: Figure.Region { First: var across } } ? across : None)
            .Bind(static span => Seq(span.From, span.To)));
    }

    [Fact]
    public void SlidersFollowTheStyleOfTheirPanelAndKeepWhatTheyStateThemselves() {
        Bound<double> amount = Measured(4d, Scale.Free.Within(0d, 8d));
        View panel = new View.Flex(PhysicalAxis.Vertical,
            new Slider<double>(amount with { Key = new Key.Named("follows"), Name = "Follows" }),
            new Slider<double>(amount with { Key = new Key.Named("differs"), Name = "Differs" }).Styled(new SliderStyle { Caption = CaptionPlace.Trailing }))
            .Styled(new SliderStyle { Caption = CaptionPlace.Above });

        Seq<string> texts = Texts(Shown(panel));
        Assert.Contains("Follows", texts, StringComparer.Ordinal);
        Assert.DoesNotContain("Differs", texts, StringComparer.Ordinal);
    }

    // --- [DRAGGING]

    [Fact]
    public void AZeroSweepLeavesTheDialValueAloneWhenDragged() {
        Slider<double> dial = new(Measured(37d, Scale.Free.Within(0d, 100d))) { Track = new ValueTrack.Arc(Fraction.MinValue) };

        Assert.Equal(37d, Moved(Dragged(dial, ui.Context), 37d, 0u, 0.125f));
    }

    [Fact]
    public void AValueOutsideTheUsualRangeDoesNotStretchTheTrack() {
        BuildContext context = ui.Context;
        Scale scale = Scale.Free.Within(-10d, 10d) with { Usual = Some((-4d, 4d)) };
        Interaction.Drag<double> bar = Dragged(new Slider<double>(Measured(9d, scale)), context);

        Gen.Int[0, 64].Sample(sample => Assert.Equal(sample / 8d - 4d, Moved(bar, 9d, 0u, sample / 64f), 1e-5d), threads: 1);
    }

    [Fact]
    public void AnUnboundedTrackMovesInBothDirectionsAroundItsCurrentValue() {
        BuildContext context = ui.Context;
        Gen.Int[-40, 40].Select(Gen.Int[0, 1]).Sample((power, side) => {
            double value = double.ScaleB(side is 0 ? -1d : 1d, power);
            Interaction.Drag<double> bar = Dragged(new Slider<double>(Measured(value, Scale.Free)), context);

            double lower = Moved(bar, value, 0u, 0.25f);
            double upper = Moved(bar, value, 0u, 0.75f);
            Assert.True(double.IsFinite(lower) && lower < value && value < upper && double.IsFinite(upper));
        }, threads: 1);
    }

    [Theory]
    [InlineData(new[] { 20d, 60d }, 0u, 0.83f, new[] { 60d, 60d })]
    [InlineData(new[] { 80d, 20d }, 1u, 0.92f, new[] { 80d, 80d })]
    [InlineData(new[] { 20d, 60d, 60d, 80d }, 1u, 0.75f, new[] { 20d, 60d, 60d, 80d })]
    [InlineData(new[] { 80d, 60d, 60d, 20d }, 2u, 0.75f, new[] { 80d, 60d, 60d, 20d })]
    public void AnOrderedThumbStopsAtTheNeighbourItIsDraggedTowardsInSequenceOrder(double[] values, uint thumb, float share, double[] expected) {
        Seq<double> held = toSeq(values);
        Interaction.Drag<Seq<double>> bar = Dragged(new Slider<Seq<double>>(Measured(held, Scale.Free.Within(0d, 100d))), ui.Context);

        Assert.Equal(toSeq(expected), Moved(bar, held, thumb, share));
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(-5d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void AnInvalidStepLeavesTheSliderContinuous(double badStep) {
        BuildContext context = ui.Context;
        Slider<double> bar = new(Measured(42.5d, Scale.Free.Within(0d, 100d) with { Step = badStep }));
        Assert.Equal(55.25d, Moved(Dragged(bar, context), 42.5d, 0u, 0.5525f), 1e-4);
    }

    // --- [TYPING]

    [Fact]
    public void AValueTypedPastALimitRefusesThroughTheBoundAndLeavesTheEntryWithoutAnInlineRefusal() {
        Atom<Seq<Edit<double>>> edits = Atom(Seq<Edit<double>>());
        Scale scale = new Scale(new Notation.Number(2)).Within(-4d, 10d);
        Bound<double> bound = Measured(3d, scale) with { Edited = edit => edits.SwapIO(held => held.Add(edit)).Map(static _ => unit) };
        View.Opening opening = Flattened(new Slider<double>(bound), ui.Context).OfType<View.Opening>().First();
        TextField entry = Assert.IsType<TextField>(opening.Opened.Value);
        entry.Value.Edited(new Edit<string>(EditPhase.Commit, static _ => "14")).Run();
        string limit = $"Up to {ui.Context.Format.Write(scale.Notation, 10d)}. Enter takes it";

        Edit<double> refusal = Assert.Single(edits.Value);
        Assert.Equal(EditPhase.Preview, refusal.Phase);
        Assert.Equal(limit, refusal.Change(3d).Match(Succ: static _ => "", Fail: static error => error.Message));
        Assert.DoesNotContain(Flattened(entry, ui.Context).OfType<View.Text>(), static text => text.Style.States.Contains(StyleState.Refused));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void OnlyAnUninterruptedSecondConfirmationCommitsTheLimitAfterTypedOverflow(bool cancel) {
        Atom<Seq<Edit<double>>> changes = Atom(Seq<Edit<double>>());
        Bound<double> gain = new(new Key.Named("gain"), "Gain", Some(1d), Observe(changes)) {
            Domain = new Domain<double>.Measured(Scale.Free.Within(-8d, 8d)),
            Settable = true,
        };
        Mount shown = ui.Open(new Slider<double>(gain), new SKSize(400f, 300f));
        InputEvent.Perform confirm = new(InputAction.Confirm, new EventTarget.Focused());
        Mount refused = Dispatch(shown,
            (new InputEvent.Perform(InputAction.Next, new EventTarget.Focused()), 1, None),
            (new InputEvent.Pressed('9'), 2, None),
            (confirm, 3, None));
        Assert.DoesNotContain(changes.Value, static edit => edit.Phase == EditPhase.Commit);
        Mount next = cancel ? Dispatch(refused, (new InputEvent.Perform(InputAction.Cancel, new EventTarget.Focused()), 4, None)) : refused;
        _ = Dispatch(next, (confirm, 5, None));

        Seq<double> committed = changes.Value.Filter(static edit => edit.Phase == EditPhase.Commit).Map(static edit => edit.Change(1d).ThrowIfFail());
        Assert.Equal<double>(cancel ? [] : [8d], committed);
    }

    [Theory]
    [InlineData("25%", 0d)]
    [InlineData("100%", 30d)]
    public void TypedPercentagesAreRelativeToTheRangeInsteadOfThePreviousValue(string text, double expected) {
        BuildContext context = ui.Context;
        Atom<Seq<Edit<double>>> changes = Atom(Seq<Edit<double>>());
        Scale scale = Scale.Free.Within(-10d, 30d);
        Bound<double> bound = new(new Key.Named("gain"), "Gain", Some(12d), Observe(changes)) {
            Domain = new Domain<double>.Measured(scale),
            Settable = true,
        };
        View.Opening opening = Assert.Single(Flattened(new Slider<double>(bound), context).OfType<View.Opening>(), static face => face.Trigger is Trigger.Typed);
        TextField entry = Assert.IsType<TextField>(opening.Opened.Value);
        _ = entry.Value.Write(EditPhase.Commit, text).Run();

        Assert.Equal(expected, Assert.Single(changes.Value).Change(12d).ThrowIfFail(), 1e-5d);
    }
}
