using System.Globalization;
using System.Numerics;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using Xunit;

namespace Rasm.UI.Tests.Controls;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TimelineTests {

    // --- [FIXTURES]

    private static Seq<View> Flattened(View root, Context context)
        => root.Cons((root switch {
            View.Flex flex => flex.Views,
            View.Grid grid => grid.Rows.Flatten(),
            View.List list => list.Keys.Map(list.Element),
            View.Scroll scroll => [scroll.Content],
            View.Layers layers => layers.Views,
            View.Fitted fitted => fitted.First.Cons(fitted.Others),
            View.Overflowing overflowing => overflowing.Views,
            View.Opening opening => [opening.Owner],
            View.Plotted plotted => plotted.Views.Map(static pinned => pinned.View),
            View.Component component => [component.Drawn(context)],
            View.Mark or View.Text or View.Glyph or View.Image or View.Native => [],
        }).Bind(child => Flattened(child, context)));

    // --- [GRIPS]

    [Fact]
    public void TimelineMovesClipAndPointGripsAndSimultaneousEdgeDragPreservesBothEnds() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(new AxisRange(0f, 100f)));
        Lens<ClipItem, Cue> timed = Lens<ClipItem, Cue>.New(static item => item.Cue, static value => item => item with { Cue = value });
        ClipItem clip = new("c1", new Cue.Clip(new AxisRange(10f, 20f)));
        ClipItem mark = new("p1", new Cue.Point(50f) { Role = StyleRole.Handle });
        Lane<ClipItem> lane = new(new Key.Named("lane"), "Audio", [clip, mark]);
        Timeline<ClipItem> timeline = new(plane, new Bound<Seq<Lane<ClipItem>>>(new Key.Named("lanes"), "Lanes", Some(Seq(lane)), static _ => unitIO) { Settable = true },
            static item => new Key.Named(item.Id), timed);

        Part.Drag<Seq<ClipItem>> handles = Flattened(timeline.Drawn(context), context).Choose(static view => view.Behavior.Part).OfType<Part.Drag<Seq<ClipItem>>>().First();

        (Seq<ClipItem> shifted, _) = handles.Grips.Moved(
            [clip, mark],
            [
                new Grip(new Key.Ordinal(0u), new Vector2(35f, 0.5f)),
                new Grip(new Key.Ordinal(4u), new Vector2(90f, 0.5f)),
                new Grip(new Key.Ordinal(3u), new Vector2(70f, 0.5f)),
            ],
            KeyModifiers.None);
        Assert.Equal(new Cue.Clip(new AxisRange(30f, 40f)), shifted[0].Cue);
        Assert.Equal(new Cue.Point(70f) { Role = StyleRole.Handle }, shifted[1].Cue);

        (Seq<ClipItem> simultaneousRight, _) = handles.Grips.Moved(
            [clip, mark],
            [
                new Grip(new Key.Ordinal(1u), new Vector2(25f, 0.5f)),
                new Grip(new Key.Ordinal(2u), new Vector2(35f, 0.5f)),
            ],
            KeyModifiers.None);
        Assert.Equal(new Cue.Clip(new AxisRange(25f, 35f)), simultaneousRight[0].Cue);

        (Seq<ClipItem> simultaneousLeft, _) = handles.Grips.Moved(
            [clip, mark],
            [
                new Grip(new Key.Ordinal(2u), new Vector2(8f, 0.5f)),
                new Grip(new Key.Ordinal(1u), new Vector2(2f, 0.5f)),
            ],
            KeyModifiers.None);
        Assert.Equal(new Cue.Clip(new AxisRange(2f, 8f)), simultaneousLeft[0].Cue);
    }

    // --- [SUPPORT]

    private sealed record ClipItem(string Id, Cue Cue);
}
