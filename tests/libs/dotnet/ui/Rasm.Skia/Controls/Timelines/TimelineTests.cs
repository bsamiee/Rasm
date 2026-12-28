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

    [Theory]
    [InlineData(25f, 35f)]
    [InlineData(2f, 8f)]
    public void MovingBothClipEndsTogetherUsesNeitherOldEndAsALimit(float from, float to) {
        ClipItem clip = new("clip", new Cue.Clip(AxisRange.Validated(10f, 20f).ThrowIfFail()));
        ClipItem mark = new("mark", new Cue.Point(50f));
        Timeline<ClipItem> timeline = new(new PlotPlane.Track(PhysicalAxis.Horizontal, AxisRange.Validated(0f, 100f).ThrowIfFail()),
            new Bound<Seq<Lane<ClipItem>>>(new Key.Named("lanes"), "Lanes", Some(Seq(new Lane<ClipItem>(new Key.Named("lane"), "Lane", [clip, mark]))), static _ => unitIO) { Settable = true },
            static item => new Key.Named(item.Id), Lens<ClipItem, Cue>.New(static item => item.Cue, static value => item => item with { Cue = value }));
        Interaction.Drag<Seq<ClipItem>> lane = Flattened(timeline, raster.Context).Choose(static view => view.Behavior.Interaction).OfType<Interaction.Drag<Seq<ClipItem>>>().First();

        Seq<ClipItem> moved = lane.Grips.Moved([clip, mark],
            [new Grip(new Key.Ordinal(1u), new Vector2(from, 0.5f)), new Grip(new Key.Ordinal(2u), new Vector2(to, 0.5f))], KeyModifiers.None).Value;

        Assert.Equal<ClipItem>([clip with { Cue = new Cue.Clip(AxisRange.Validated(from, to).ThrowIfFail()) }, mark], moved);
    }

    [Fact]
    public void AnUnnamedReadOnlyTimelineSharesTheStripScrollWithoutAddingAVerticalScroller() {
        Seq<Key> strip = [new Key.Ordinal(1u), new Key.Ordinal(2u)];
        Timeline<ClipItem> timeline = new(new Key.Named("track"), "Lane", PlotPlane.Track.Unit(PhysicalAxis.Horizontal),
            Seq(new ClipItem("beat", new Cue.Point(0.5f))), static item => new Key.Named(item.Id), static item => item.Cue) {
            Follows = Some(strip),
            Ends = Some(("Start", "End")),
        };

        Seq<View> views = Flattened(timeline, raster.Context);
        View.Scroll scroll = Assert.Single(views.OfType<View.Scroll>());

        Assert.Equal((PhysicalAxis.Horizontal, Some(strip)), (scroll.Axis, scroll.Follows));
        Assert.Equal(["Start", "End"], Texts(views).Filter(static label => label is "Start" or "End"), StringComparer.Ordinal);
    }

    [Fact]
    public void TheRulerOfFramesFarFromZeroReadsTheirOwnNumbers() {
        const long First = 100_000_000L;
        SequenceDomain.Sampled frames = SequenceDomain.Sampled.Validated(24L, First).ThrowIfFail();
        Timeline<ClipItem> timeline = new(new Key.Named("track"), "Frames", frames.Track().ThrowIfFail(), Seq<ClipItem>(), static item => new Key.Named(item.Id), static item => item.Cue) { Domain = frames };
        AxisGuide guide = Assert.Single(Flattened(timeline, raster.Context).OfType<View.Plotted>().SelectMany(static plot => plot.Guides));
        string label = guide.Format.IfNone(static () => _ => "")(frames.Coordinate(First + 5L));

        Assert.Equal(First + 5L, long.Parse(label, NumberStyles.Number, raster.Context.Format.Culture));
    }
}
