using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Images;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FilmstripTests(RasterFixture raster) {
    internal sealed record Tagged(string Name, [property: System.ComponentModel.DataAnnotations.Key] string Code);

    internal sealed record Catalogued(Seq<Tagged> Rows) {
        public Seq<Key> Chosen { get; init; }
    }

    [Fact]
    public void ZeroHeightFramesFallBackToSquareCards() {
        Key card = new Key.Ordinal(0u);
        CollectionView<Key> film = new(new Bound<Seq<Key>>(RasterFixture.Pane, "Frames", Some(Seq(card)), static _ => unitIO),
            static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = new Arrangement.Frames { Height = Fixed(0f), Rest = Fixed(80f) },
        };

        SKRect frame = Framed(raster.Open(film, new SKSize(240f, 160f)), card);
        Assert.True(frame.Width > 0f);
        Assert.Equal(frame.Width, frame.Height, 0.5f);
    }

    [Fact]
    public void ChoosingAFrameWritesTheTouchedOrderBackToTheCollection() {
        Context context = raster.Context;
        Catalogued start = new([new Tagged("A", "a"), new Tagged("B", "b"), new Tagged("C", "c")]) { Chosen = [new Key.Named("c")] };
        Atom<Seq<Edit<Catalogued>>> changes = Atom(Seq<Edit<Catalogued>>());
        Items<Catalogued, Tagged> frames = new Items<Catalogued, Tagged>(Property.Of(static (Catalogued state) => state.Rows)) {
            Selected = Some<Field<Catalogued>>(new Field<Catalogued, Seq<Key>>(Property.Of(static (Catalogued state) => state.Chosen))),
        }.Styled(arrangement: new Arrangement.Frames());
        Form<Catalogued> form = new(new Snapshot<Catalogued>([start], (_, edit) => Observe(changes)(edit)), new Group<Catalogued>(frames)) { Layout = new SessionLayout(RasterFixture.Pane) };
        CollectionView<Tagged> strip = Assert.Single(Flattened(form, context).OfType<CollectionView<Tagged>>());
        Bound<Selection> selection = Assert.Single(strip.Chosen.ToSeq());
        Selection current = Assert.Single(selection.Value.ToSeq());
        Seq<Key> keys = start.Rows.Map(strip.Identity);
        _ = selection.Write(EditPhase.Commit, current.Pressed(keys, new Key.Named("a"), KeyModifiers.Primary, clicked: true)).Run();

        Catalogued edited = Assert.Single(changes.Value).Change(start).ThrowIfFail();
        Assert.Equal<Key>([new Key.Named("c"), new Key.Named("a")], edited.Chosen);
        Assert.Equal(start.Rows, edited.Rows);
    }

    [Fact]
    public void AWeightedStripSharesSpaceByPositiveWeightAndExcludesANegativeWeight() {
        Catalogued state = new([new Tagged("First", "a"), new Tagged("Omitted", "b"), new Tagged("Last", "c")]);
        Items<Catalogued, Tagged> items = new Items<Catalogued, Tagged>(Property.Of(static (Catalogued row) => row.Rows)) {
            Weight = Some<Func<Catalogued, Tagged, float>>(static (row, item) => item == row.Rows[0] ? 1f : item == row.Rows[1] ? -2f : 3f),
        }.Styled(arrangement: Some<Arrangement>(new Arrangement.Frames { Height = Fixed(60f) }));
        Form<Catalogued> form = new(new Snapshot<Catalogued>([state], static (_, _) => unitIO), new Group<Catalogued>(items)) {
            Layout = new SessionLayout(RasterFixture.Pane),
        };
        Mount mount = raster.Open(form, new SKSize(520f, 240f));
        SKRect first = Framed(mount, new Key.Named(state.Rows[0].Code));
        SKRect last = Framed(mount, new Key.Named(state.Rows[2].Code));

        Assert.True(first.Width > 0f && first.Right <= last.Left);
        Assert.Equal(first.Width * 3f, last.Width, 1f);
        Assert.DoesNotContain(mount.Spoken[RasterFixture.Pane].Flattened, node => node.Spoken.Label == Some(state.Rows[1].Name) && node.Frame.Width > 0f);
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
        Mount cancelled = Dispatch(start, (Pointer(EditPhase.Begin, at), 1, None), (Pointer(EditPhase.Cancel, at), 2, None));
        Mount opened = Dispatch(cancelled, (new InputEvent.Perform(InputAction.ShowMenu, new EventTarget.At(at)), 3, None));
        Assert.Empty(activated.Value);
        MountedPane menu = Assert.Single(opened.Panes, static pane => !pane.Pane.Equals(RasterFixture.Pane));
        Seq<AccessibilityNode> commands = opened.Spoken[menu.Pane].Flattened;
        Assert.DoesNotContain(commands, node => node.Spoken.Label == Some(rows[0].Code));
        AccessibilityNode command = Assert.Single(commands, node => node.Spoken.Label == Some(rows[1].Code));
        Dispatch invoked = opened.Receive(menu.Pane, new InputEvent.Perform(InputAction.Press, new EventTarget.Element(command.Key)), NodaTime.Duration.FromMilliseconds(4)).Dispatch;
        invoked.Effects.Iter(static effect => effect.Run());
        Assert.Equal(rows[1], Assert.Single(activated.Value));
    }

    [Fact]
    public void HoveringASiblingWidensItAndKeepsTheChosenFrameWidth() {
        Seq<Key> keys = [new Key.Ordinal(0u), new Key.Ordinal(1u), new Key.Ordinal(2u)];
        CollectionView<Key> strip = new(new Bound<Seq<Key>>(new Key.Named("strip"), "Frames", Some(keys), static _ => unitIO),
            static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = new Arrangement.Frames {
                Rest = Fixed(60f),
                Chosen = Some(new StyleLength(144f)),
                Hovered = Some(new StyleLength(32f)),
            },
            Chosen = Some(new Bound<Selection>(new Key.Named("selected"), "Selected", Some<Selection>(new Selection.One(Some(keys[1]))), static _ => unitIO) { Settable = true }),
        };
        Mount start = raster.Open(strip, new SKSize(440f, 160f));
        SKRect first = Framed(start, keys[0]);
        Mount over = start.Receive(RasterFixture.Pane, new InputEvent.Hover(Some(new SKPoint(first.MidX, first.MidY))), NodaTime.Duration.FromMilliseconds(10)).Next;
        Mount settled = over.Advance(NodaTime.Duration.FromSeconds(1)).Next;

        Assert.Equal(first.Width + 32f, Framed(settled, keys[0]).Width, 0.5f);
        Assert.Equal(Framed(start, keys[1]).Width, Framed(settled, keys[1]).Width, 0.5f);
        Assert.Equal(Framed(start, keys[2]).Left + 32f, Framed(settled, keys[2]).Left, 0.5f);
        Mount left = settled.Receive(RasterFixture.Pane, new InputEvent.Hover(None), NodaTime.Duration.FromMilliseconds(1010)).Next;
        Mount restored = left.Advance(NodaTime.Duration.FromSeconds(2)).Next;
        Assert.Equal(first, Framed(restored, keys[0]));
        Assert.Equal(Framed(start, keys[1]), Framed(restored, keys[1]));
    }

    [Fact]
    public void VerticalWheelMotionMovesAnOverflowingFilmStripByThePreciseDeviceDistance() {
        Seq<Key> keys = [.. Enumerable.Range(0, 8).Select(static index => new Key.Ordinal((uint)index))];
        StyleLength rest = new(80f);
        CollectionView<Key> strip = new(new Bound<Seq<Key>>(new Key.Named("strip"), "Frames", Some(keys), static _ => unitIO),
            static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = new Arrangement.Frames { Rest = new Sizing.Fixed(rest) { Limits = new Limits(Some(rest), None) } },
        };
        Mount start = raster.Open(strip, new SKSize(280f, 120f));
        SKRect frame = Framed(start, keys[1]);
        InputEvent.Scroll wheel = new(EditPhase.Step, new SKPoint(frame.MidX, frame.MidY), new Vector2(0f, -29f)) { Precise = true };
        Mount moved = start.Receive(RasterFixture.Pane, wheel, NodaTime.Duration.FromMilliseconds(10)).Next;
        SKRect scrolled = Framed(moved, keys[1]);

        Assert.Equal(frame.Left - 29f, scrolled.Left, 0.5f);
        Assert.Equal(frame.Top, scrolled.Top);
    }
}
