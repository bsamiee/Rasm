using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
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

public sealed class CollectionViewTests(RasterFixture ui) {
    internal sealed record Tagged(string Name, [property: System.ComponentModel.DataAnnotations.Key] string Code);

    internal sealed record Catalogued(Seq<Tagged> Rows);

    [Fact]
    public void AnAddCommandCannotRunForOnlyTheFirstOfTwoSelectedCollections() {
        Catalogued empty = new([]);
        Catalogued full = new([new Tagged("First", "a")]);
        Atom<Seq<Catalogued>> added = Atom(Seq<Catalogued>());
        Items<Catalogued, Tagged> items = new(Property.Of(static (Catalogued state) => state.Rows)) {
            Added = Some<Command<Catalogued>>(new Command<Catalogued>.Run(state => state.Rows.IsEmpty ? Fin.Succ(Observe(added)(state)) : Fault.Of(SkiaReason.Missing, RasterFixture.Pane))),
        };
        Snapshot<Catalogued> selected = new([empty, full], static (_, _) => unitIO);

        Assert.True(Assert.IsType<CollectionView<Tagged>>(Form.Control(items, selected)).Added.IsNone);
        CollectionView<Tagged> allowed = Assert.IsType<CollectionView<Tagged>>(Form.Control(items, selected with { Targets = [empty] }));
        _ = Assert.Single(allowed.Added.ToSeq()).Run();
        Assert.Equal<Catalogued>([empty], added.Value);
    }

    [Theory]
    [InlineData(true, false)]
    [InlineData(false, true)]
    public void TabbedItemsOfferReorderingAndDismissalEachOnlyWhereAllowed(bool ordered, bool removable) {
        Seq<Key> keys = [new Key.Named("a"), new Key.Named("b")];
        Atom<Seq<Edit<Seq<Key>>>> edits = Atom(Seq<Edit<Seq<Key>>>());
        CollectionView<Key> tabs = new(new Bound<Seq<Key>>(RasterFixture.Pane, "Tabs", Some(keys), Observe(edits)) { Settable = true },
            key => new Item<Key>(key.Identifier) { Pinned = key == keys[0] }, identity) {
            Arrangement = new Arrangement.Tabs(),
            Chosen = new Bound<Selection>(new Key.Named("chosen"), "Chosen", Some<Selection>(new Selection.One(keys.Head)), static _ => unitIO) { Settable = true },
            Ordered = ordered,
            Removable = removable,
        };

        Seq<View> drawn = Flattened(tabs, ui.Context);
        Interaction.Choose choose = Assert.Single(drawn.Choose(static view => view.Behavior.Interaction).OfType<Interaction.Choose>());
        drawn.Filter(static view => view.Style.Role == Some(StyleRole.Dismiss))
            .Iter(view => Assert.IsType<Interaction.Press>(Assert.Single(view.Behavior.Interaction.ToSeq())).Run(SKRect.Empty).Run());
        Key later = new Key.Named("c");
        Assert.Equal<Seq<Key>>(removable ? [[keys[0], later]] : [], edits.Value.Map(edit => edit.Change(keys.Add(later)).ThrowIfFail()));
        Assert.Equal((ordered, removable), (choose.Ordered, choose.Removable));
        Assert.True(choose.Order.Exists(static order => order.Settable));
    }

    [Fact]
    public void MatchedItemsComeFirstByScoreAndTheOthersStillAnswerTheWords() {
        Seq<Key> keys = [new Key.Named("glass"), new Key.Named("mossy wall"), new Key.Named("brick"), new Key.Named("slate")];
        HashMap<Key, SearchMatch> matches = [
            (keys[2], new SearchMatch(Fraction.Create(0.4f)) { Facts = [new SearchFact("moss in the joints")] }),
            (keys[3], new SearchMatch(Fraction.Create(0.9f))),
        ];
        CollectionView<Key> list = new(new Bound<Seq<Key>>(RasterFixture.Pane, "Materials", Some(keys), static _ => unitIO) { Settable = true },
            static key => new Item<Key>(key.Identifier) { Section = key.Identifier }, identity) {
            Find = Search.Of("mossy"),
            Matched = Some<Func<Key, Option<SearchMatch>>>(key => matches.Find(key)),
        };

        Seq<View> drawn = Flattened(list, ui.Context);
        Interaction.Choose choose = Assert.Single(drawn.Choose(static view => view.Behavior.Interaction).OfType<Interaction.Choose>());

        Assert.Equal<Key>([keys[3], keys[2], keys[1]], choose.Keys);
        Assert.False(choose.Ordered);
        Assert.DoesNotContain(drawn, static view => view.Style.Role == Some(StyleRole.Header));
        Assert.Contains("moss in the joints", Texts(drawn), StringComparer.Ordinal);
    }

    [Fact]
    public void ReturnInTheSearchFieldOpensTheBestMatch() {
        Seq<Key> keys = [new Key.Named("glass"), new Key.Named("brick"), new Key.Named("brick slip")];
        Atom<Seq<Key>> opened = Atom(Seq<Key>());
        CollectionView<Key> list = new(new Bound<Seq<Key>>(RasterFixture.Pane, "Materials", Some(keys), static _ => unitIO), static key => new Item<Key>(key.Identifier), identity) {
            Query = Some(new Bound<string>(new Key.Named("query"), "Search", Some("brick"), static _ => unitIO) { Settable = true }),
            Matched = Some<Func<Key, Option<SearchMatch>>>(key => key == keys[2] ? Some(new SearchMatch(Fraction.Create(0.8f))) : None),
            Activated = Some(Observe(opened)),
        };

        TextField field = Assert.Single(Flattened(list, ui.Context).OfType<TextField>());
        _ = Assert.Single(field.Submitted.ToSeq())("brick").Run();

        Assert.Equal<Key>([keys[2]], opened.Value);
    }

    public static TheoryData<Arrangement> Arrangements => [new Arrangement.List { Height = Fixed(320f) }, new Arrangement.Gallery { Tile = Fixed(96f), FillOdd = false }];

    [Theory]
    [MemberData(nameof(Arrangements), DisableDiscoveryEnumeration = true)]
    public void ThousandsOfIndexedItemsMakeTheFacesInViewAlone(Arrangement arrangement) {
        Seq<Key> keys = [.. Enumerable.Range(0, 2000).Select(static index => new Key.Ordinal((uint)index))];
        Atom<HashSet<Key>> faced = Atom(HashSet<Key>());
        CollectionView<Key> materials = new(new Bound<Seq<Key>>(RasterFixture.Pane, "Materials", Some(keys), static _ => unitIO) { Settable = true }, key => {
            _ = faced.Swap(made => made.TryAdd(key));
            return new Item<Key>(key.Identifier);
        }, identity) {
            Arrangement = arrangement,
            Indexed = Some<Func<Key, IndexEntry>>(static key => new IndexEntry([key.Identifier]) { Section = key is Key.Ordinal { Index: < 1000u } ? "Mine" : "Stock" }),
        };

        _ = ui.Open(materials, new SKSize(480f, 320f));

        Assert.InRange(faced.Value.Count, 1, 200);
    }

    // --- [DRAGS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void ANestedItemIsHandedOnWithTheItemsAroundIt(bool tabled) {
        (Key wall, Key brick) = (new Key.Named("wall"), new Key.Named("brick"));
        Atom<Seq<Key>> carried = Atom(Seq<Key>());
        CollectionView<Key> parts = new(Bound.ReadOnly(RasterFixture.Pane, "Parts", Seq(wall)), static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = tabled ? new Arrangement.Table() : new Arrangement.Outline(),
            Columns = Some(Seq(new Column<Key>(new Key.Named("name"), "Name") { Text = Some<Func<Key, string>>(static key => key.Identifier) })),
            Children = Some<Func<Key, Seq<Key>>>(key => key == wall ? [brick] : []),
            Open = Some(Bound.ReadOnly(new Key.Named("open"), "Open", HashSet(wall))),
            Carried = Some<Func<Seq<Key>, Func<EditPhase, IO<bool>>>>(moving => _ => carried.SwapIO(held => held + moving).Map(static _ => true)),
        };
        CollectionView<Key> named = parts with {
            Lifted = Some<Func<Seq<Seq<Key>>, DataTransfer>>(static moving => new DataTransfer.Text(string.Join('\n', moving.Map(static chain => string.Join('/', chain.Map(static key => key.Identifier)))))),
        };
        Lift Lifted(CollectionView<Key> view) => Assert.Single(Flattened(view, ui.Context).Choose(static drawn => drawn.Behavior.Lift));

        Assert.Equal<Seq<Key>>([[wall, brick]], Assert.IsType<DataTransfer.Keys>(Lifted(parts).Payload([brick]).Run()).Paths);
        Assert.Equal(new DataTransfer.Text("wall/brick"), Lifted(named).Payload([brick]).Run());
        Assert.True(Assert.Single(Lifted(named).Outside.ToSeq())([brick])(EditPhase.Commit).Run());
        Assert.Equal<Key>([brick], carried.Value);
    }

    public static TheoryData<Arrangement> Receiving => [.. Arrangements, new Arrangement.Frames { Rest = Fixed(80f) }, new Arrangement.Table()];

    [Theory]
    [MemberData(nameof(Receiving), DisableDiscoveryEnumeration = true)]
    public void AListTakesADropFromElsewhereAndLetsItsOwnDragEndQuietly(Arrangement arrangement) {
        Seq<Key> keys = [new Key.Named("brick"), new Key.Named("slate")];
        Atom<Seq<string>> dropped = Atom(Seq<string>());
        CollectionView<Key> materials = new(Bound.ReadOnly(RasterFixture.Pane, "Materials", keys), static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = arrangement,
            Columns = Some(Seq(new Column<Key>(new Key.Named("name"), "Name") { Text = Some<Func<Key, string>>(static key => key.Identifier) })),
            Lifted = Some<Func<Seq<Seq<Key>>, DataTransfer>>(static _ => new DataTransfer.Text("own")),
            Dropped = Some(Drop.Of<DataTransfer.Text>((text, _, _) => Observe(dropped)(text.Value))),
        };
        View folder = new View.Flex(PhysicalAxis.Vertical, materials.Grown()) {
            Behavior = Behavior.None with { Drop = Drop.Of<DataTransfer.Files>((_, _, _) => Observe(dropped)("files")) },
        };
        Mount mount = ui.Open(folder, new SKSize(480f, 320f));
        (SKRect from, SKRect to) = (Framed(mount, keys[0]), Framed(mount, keys[1]));
        SKPoint target = new(to.MidX, to.MidY);

        _ = Dispatch(mount, (Pointer(EditPhase.Begin, new SKPoint(from.MidX, from.MidY)), 10, None), (Pointer(EditPhase.Preview, target), 40, None),
            (Pointer(EditPhase.Commit, target), 70, None), (new InputEvent.Drop(EditPhase.Commit, target, new DataTransfer.Text("elsewhere")), 100, None));

        Assert.Equal<string>(["elsewhere"], dropped.Value);
    }
}
