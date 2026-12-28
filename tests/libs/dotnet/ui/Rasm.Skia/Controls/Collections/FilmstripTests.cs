using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Hosting;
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

namespace Rasm.Skia.Tests.Controls.Collections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FilmstripTests(RasterFixture raster) {
    internal sealed record Tagged(string Name, [property: System.ComponentModel.DataAnnotations.Key] string Code);

    internal sealed record Catalogued(Seq<Tagged> Rows) {
        public Seq<Key> Chosen { get; init; }
    }

    private static CollectionView<Key> Strip(int count, Arrangement.Frames frames)
        => new(Bound.ReadOnly<Seq<Key>>(new Key.Named("strip"), "Frames", [.. Enumerable.Range(0, count).Select(static index => new Key.Ordinal((uint)index))]),
            static key => new Item<Key>(key.Identifier), identity) { Arrangement = frames };

    [Fact]
    public void ZeroHeightFramesFallBackToSquareCards() {
        SKRect frame = Framed(raster.Open(Strip(1, new Arrangement.Frames { Height = Fixed(0f), Rest = Fixed(80f) }), new SKSize(240f, 160f)), new Key.Ordinal(0u));

        Assert.True(frame.Width > 0f);
        Assert.Equal(frame.Width, frame.Height, 0.5f);
    }

    [Fact]
    public void ChoosingAFrameWritesTheTouchedOrderIntoTheMemberThatHoldsIt() {
        Catalogued start = new([new Tagged("A", "a"), new Tagged("B", "b"), new Tagged("C", "c")]) { Chosen = [new Key.Named("c")] };
        Atom<Seq<Edit<Catalogued>>> changes = Atom(Seq<Edit<Catalogued>>());
        Items<Catalogued, Tagged> frames = Row.Each(static (Catalogued state) => state.Rows) with { Selected = Some<Field<Catalogued>>(Row.Of(static (Catalogued state) => state.Chosen)) };
        Form<Catalogued> form = new(new Snapshot<Catalogued>([start], (_, edit) => Observe(changes)(edit)), new Group<Catalogued>(frames.Styled(arrangement: new Arrangement.Frames())));
        CollectionView<Tagged> strip = Assert.Single(Flattened(form, raster.Context).OfType<CollectionView<Tagged>>());
        Bound<Selection> selection = Assert.Single(strip.Chosen.ToSeq());

        _ = selection.Write(EditPhase.Commit, Assert.Single(selection.Value.ToSeq())
            .Pressed(start.Rows.Map(strip.Identity), new Key.Named("a"), KeyModifiers.Primary, clicked: true)).Run();

        Catalogued edited = Assert.Single(changes.Value).Change(start).ThrowIfFail();
        Assert.Equal<Key>([new Key.Named("c"), new Key.Named("a")], edited.Chosen);
        Assert.Equal(start.Rows, edited.Rows);
    }

    [Fact]
    public void AWeightedStripSharesSpaceByPositiveWeightAndExcludesANegativeWeight() {
        Catalogued state = new([new Tagged("First", "a"), new Tagged("Omitted", "b"), new Tagged("Last", "c")]);
        Items<Catalogued, Tagged> items = Row.Each(static (Catalogued row) => row.Rows) with {
            Weight = Some<Func<Catalogued, Tagged, float>>(static (row, item) => item == row.Rows[0] ? 1f : item == row.Rows[1] ? -2f : 3f),
        };
        Form<Catalogued> form = new(new Snapshot<Catalogued>([state], static (_, _) => unitIO), new Group<Catalogued>(items.Styled(arrangement: new Arrangement.Frames { Height = Fixed(60f) })));
        Mount mount = raster.Open(form, new SKSize(520f, 240f));
        SKRect first = Framed(mount, new Key.Named(state.Rows[0].Code));
        SKRect last = Framed(mount, new Key.Named(state.Rows[2].Code));

        Assert.True(first.Width > 0f && first.Right <= last.Left);
        Assert.Equal(first.Width * 3f, last.Width, 1f);
        Assert.DoesNotContain(mount.Accessibility[Pane].Flattened, node => node.Properties.Label == Some(state.Rows[1].Name) && node.Frame.Width > 0f);
    }

    [Fact]
    public void AMenuRequestAfterCancellingAPressTargetsOnlyTheFrameUnderThePointer() {
        Seq<Tagged> rows = [new("First", "north"), new("Second", "south")];
        Atom<Seq<Tagged>> activated = Atom(Seq<Tagged>());
        CollectionView<Tagged> frames = new(new Bound<Seq<Tagged>>(new Key.Named("frames"), "Frames", Some(rows), static _ => unitIO),
            item => new Item<Tagged>(item.Name) { Actions = [Row.Run<Tagged>(item.Code, _ => Observe(activated)(item))] },
            static item => new Key.Named(item.Code)) {
            Arrangement = new Arrangement.Frames { Rest = Fixed(80f) },
        };
        Mount start = raster.Open(frames, new SKSize(440f, 280f));
        SKRect frame = Framed(start, new Key.Named(rows[1].Code));
        SKPoint at = new(frame.MidX, frame.MidY);
        Mount opened = Dispatch(start, (Pointer(EditPhase.Begin, at), 1, None), (Pointer(EditPhase.Cancel, at), 2, None),
            (new InputEvent.Perform(InputAction.ShowMenu, new EventTarget.At(at)), 3, None));
        Assert.Empty(activated.Value);
        PresentedPane menu = Assert.Single(opened.Panes, static pane => pane.Key != Pane);
        Seq<AccessibilityNode> commands = opened.Accessibility[menu.Key].Flattened;
        Assert.DoesNotContain(commands, node => node.Properties.Label == Some(rows[0].Code));
        AccessibilityNode command = Assert.Single(commands, node => node.Properties.Label == Some(rows[1].Code));
        Dispatch invoked = opened.Receive(menu.Key, new InputEvent.Perform(InputAction.Press, new EventTarget.Element(command.Key)), NodaTime.Duration.FromMilliseconds(4)).Dispatch;
        invoked.Effects.Iter(static effect => effect.Run());
        Assert.Equal(rows[1], Assert.Single(activated.Value));
    }

    [Fact]
    public void HoveringASiblingWidensItAndKeepsTheChosenFrameWidth() {
        CollectionView<Key> strip = Strip(3, new Arrangement.Frames { Rest = Fixed(60f), Chosen = Some(new StyleLength(144f)), Hovered = Some(new StyleLength(32f)) });
        (Key hovered, Key chosen, Key beyond) = (new Key.Ordinal(0u), new Key.Ordinal(1u), new Key.Ordinal(2u));
        Mount start = raster.Open(strip with { Chosen = Bound.ReadOnly<Selection>(new Key.Named("selected"), "Selected", new Selection.One(chosen)) }, new SKSize(440f, 160f));
        SKRect first = Framed(start, hovered);

        Mount over = Dispatch(start, (new InputEvent.Hover(Some(new SKPoint(first.MidX, first.MidY))), 10, None)).Advance(NodaTime.Duration.FromSeconds(1)).Next;

        Assert.Equal(first.Width + 32f, Framed(over, hovered).Width, 0.5f);
        Assert.Equal(Framed(start, chosen).Width, Framed(over, chosen).Width, 0.5f);
        Assert.Equal(Framed(start, beyond).Left + 32f, Framed(over, beyond).Left, 0.5f);

        Mount left = Dispatch(over, (new InputEvent.Hover(None), 1010, None)).Advance(NodaTime.Duration.FromSeconds(2)).Next;

        Assert.Equal((first, Framed(start, chosen)), (Framed(left, hovered), Framed(left, chosen)));
    }

    [Fact]
    public void VerticalWheelMotionMovesAnOverflowingFilmStripByThePreciseDeviceDistance() {
        StyleLength rest = new(80f);
        Mount start = raster.Open(Strip(8, new Arrangement.Frames { Rest = new Sizing.Fixed(rest) { Limits = new Limits(Some(rest), None) } }), new SKSize(280f, 120f));
        Key second = new Key.Ordinal(1u);
        SKRect frame = Framed(start, second);

        Mount moved = Dispatch(start, (new InputEvent.Scroll(EditPhase.Step, new SKPoint(frame.MidX, frame.MidY), new Vector2(0f, -29f)) { Precise = true }, 10, None));

        Assert.Equal(frame.Left - 29f, Framed(moved, second).Left, 0.5f);
        Assert.Equal(frame.Top, Framed(moved, second).Top);
    }
}
