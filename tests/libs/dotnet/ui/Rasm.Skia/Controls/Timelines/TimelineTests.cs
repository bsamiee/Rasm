using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Tests.Rendering;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Timelines;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TimelineTests(RasterFixture raster) {
    private sealed record ClipItem(string Id, Cue Cue);

    private static readonly PlotPlane.Track s_plane = new(PhysicalAxis.Horizontal, AxisRange.Validated(0f, 100f).ThrowIfFail());

    private static Timeline<ClipItem> Edited(params Seq<Lane<ClipItem>> lanes)
        => new(s_plane, new Bound<Seq<Lane<ClipItem>>>(new Key.Named("lanes"), "Lanes", Some(lanes), static _ => unitIO) { Settable = true },
            static item => new Key.Named(item.Id), Lens<ClipItem, Cue>.New(static item => item.Cue, static value => item => item with { Cue = value }));

    private Seq<Interaction.Drag<Seq<ClipItem>>> Lanes(Timeline<ClipItem> timeline)
        => toSeq(Flattened(timeline, raster.Context).Choose(static view => view.Behavior.Interaction).OfType<Interaction.Drag<Seq<ClipItem>>>()).Strict();

    // --- [MOVING]

    [Theory]
    [InlineData(25f, 35f)]
    [InlineData(2f, 8f)]
    public void MovingBothClipEndsTogetherUsesNeitherOldEndAsALimit(float from, float to) {
        ClipItem clip = new("clip", new Cue.Clip(AxisRange.Validated(10f, 20f).ThrowIfFail()));
        ClipItem mark = new("mark", new Cue.Point(50f));
        Interaction.Drag<Seq<ClipItem>> lane = Lanes(Edited(new Lane<ClipItem>(new Key.Named("lane"), "Lane", [clip, mark])))[0];

        Seq<ClipItem> moved = lane.Grips.Moved([clip, mark],
            [new Grip(new Key.Ordinal(1u), new Vector2(from, 0.5f)), new Grip(new Key.Ordinal(2u), new Vector2(to, 0.5f))], KeyModifiers.None).Value;

        Assert.Equal<ClipItem>([clip with { Cue = new Cue.Clip(AxisRange.Validated(from, to).ThrowIfFail()) }, mark], moved);
    }

    [Fact]
    public void ACueSnapsToThePlayheadAndTheCuesOfOtherLanesButNotToWhereItLies() {
        Timeline<ClipItem> timeline = Edited(
            new Lane<ClipItem>(new Key.Named("first"), "First", [new ClipItem("a", new Cue.Point(20f))]),
            new Lane<ClipItem>(new Key.Named("second"), "Second", [new ClipItem("b", new Cue.Point(60f))])) with {
            SnapToCues = true,
            Playhead = new Bound<float>(new Key.Named("playhead"), "Playhead", Some(45f), static _ => unitIO) { Settable = true },
        };
        Seq<Interaction.Drag<Seq<ClipItem>>> lanes = Lanes(timeline);

        Assert.Equal<float>([60f, 45f], lanes[0].Detents.Map(static at => at.X));
        Assert.Equal<float>([20f, 45f], lanes[1].Detents.Map(static at => at.X));
    }

    [Fact]
    public void AnInsertedCueLandsOnTheStepOfTheDomain() {
        SequenceDomain.Sampled frames = SequenceDomain.Sampled.Validated(101L).ThrowIfFail();
        Timeline<ClipItem> timeline = Edited(new Lane<ClipItem>(new Key.Named("lane"), "Lane", [])) with {
            Domain = frames,
            Inserted = Some<Func<Lane<ClipItem>, float, Option<ClipItem>>>(static (_, at) => new ClipItem("new", new Cue.Point(at))),
        };
        (Seq<ClipItem> items, Key key) = Lanes(timeline)[0].Grips.Placed.Bind(place => place([], new Vector2(33.4f, 0.5f), None, KeyModifiers.None)).IfNone(([], RasterFixture.Pane));

        Assert.Equal(new ClipItem("new", new Cue.Point(33f)), Assert.Single(items));
        Assert.Equal(new Key.Named("new"), key);
    }

    // --- [RULER]

    [Fact]
    public void TheRulerOfFramesFarFromZeroReadsTheirOwnNumbers() {
        const long First = 100_000_000L;
        SequenceDomain.Sampled frames = SequenceDomain.Sampled.Validated(24L, First).ThrowIfFail();
        Timeline<ClipItem> timeline = new(new Key.Named("track"), "Frames", frames.Track().ThrowIfFail(), Seq<ClipItem>(), static item => new Key.Named(item.Id), static item => item.Cue) { Domain = frames };
        Guide guide = Assert.Single(Flattened(timeline, raster.Context).OfType<View.Plotted>().SelectMany(static plot => plot.Guides));
        string label = guide.Format.IfNone(static () => _ => "")(frames.Coordinate(First + 5L));

        Assert.Equal(First + 5L, long.Parse(label, NumberStyles.Number, raster.Context.Format.Culture));
    }
}
