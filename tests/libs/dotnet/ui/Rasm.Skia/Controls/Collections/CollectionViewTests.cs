using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Hosting;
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
            Added = Some<Command<Catalogued>>(new Command<Catalogued>.Run(state => state.Rows.IsEmpty ? Fin.Succ(Observe(added)(state)) : Fault.Of(SkiaReason.Missing, Pane))),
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
        CollectionView<Key> tabs = new(new Bound<Seq<Key>>(Pane, "Tabs", Some(keys), Observe(edits)) { Settable = true },
            key => new Item<Key>(key.Identifier) { Pinned = key == keys[0] }, identity) {
            Arrangement = new Arrangement.Tabs(),
            Chosen = Bound.ReadOnly<Selection>(new Key.Named("chosen"), "Chosen", new Selection.One(keys.Head)),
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
    public void ASearchTermFindsTheCardWithoutBecomingItsCaption() {
        Tagged wanted = new("Veil", "a");
        Tagged other = new("Glow", "b");
        CollectionView<Tagged> gallery = new(Bound.ReadOnly(Pane, "Tiles", Seq(wanted, other)),
            item => new Item<Tagged>(item.Name) { Terms = item == wanted ? ["haze", "mist"] : ["light"] }, static item => new Key.Named(item.Code)) {
            Find = Search.Of("MIST"),
            Arrangement = new Arrangement.Gallery(),
        };

        Seq<AccessibilityNode> nodes = ui.Open(gallery, new SKSize(480f, 320f)).Accessibility[Pane].Flattened;

        Assert.Equal(Some(wanted.Name), Assert.Single(nodes, node => node.Path.Last == Some<Key>(new Key.Named(wanted.Code))).Properties.Label);
        Assert.DoesNotContain(nodes, node => node.Path.Last == Some<Key>(new Key.Named(other.Code)));
    }

    // --- [DRAGS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void ANestedItemIsHandedOnWithTheItemsAroundIt(bool tabled) {
        (Key wall, Key brick) = (new Key.Named("wall"), new Key.Named("brick"));
        Atom<Seq<Key>> carried = Atom(Seq<Key>());
        CollectionView<Key> parts = new(Bound.ReadOnly(Pane, "Parts", Seq(wall)), static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = tabled ? new Arrangement.Table() : new Arrangement.List(),
            Columns = Some(Seq(new Column<Key>(new Key.Named("name"), "Name") { Text = Some<Func<Key, string>>(static key => key.Identifier) })),
            Children = Some<Func<Key, Seq<Key>>>(key => key == wall ? [brick] : []),
            Open = Some(Bound.ReadOnly(new Key.Named("open"), "Open", HashSet(wall))),
            Carried = Some<Func<Seq<Key>, Func<EditPhase, IO<bool>>>>(moving => _ => carried.SwapIO(held => held + moving).Map(static _ => true)),
        };
        CollectionView<Key> named = parts with {
            Lifted = Some<Func<Seq<Seq<Key>>, DataTransfer>>(static moving => string.Join('\n', moving.Map(static chain => string.Join('/', chain.Map(static key => key.Identifier))))),
        };
        Lift Lifted(CollectionView<Key> view) => Assert.Single(Flattened(view, ui.Context).Choose(static drawn => drawn.Behavior.Lift));

        Assert.Equal<Seq<Key>>([[wall, brick]], Assert.IsType<CarriedItems>(Lifted(parts).Payload([brick]).Run().Value).Paths);
        Assert.Equal("wall/brick", Lifted(named).Payload([brick]).Run().Value);
        Assert.True(Assert.Single(Lifted(named).Outside.ToSeq())([brick])(EditPhase.Commit).Run());
        Assert.Equal<Key>([brick], carried.Value);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AListTakesADropFromElsewhereAndLetsItsOwnDragEndQuietly(bool tabled) {
        Seq<Key> keys = [new Key.Named("brick"), new Key.Named("slate")];
        Atom<Seq<string>> dropped = Atom(Seq<string>());
        CollectionView<Key> materials = new(Bound.ReadOnly(Pane, "Materials", keys), static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = tabled ? new Arrangement.Table() : new Arrangement.List { Height = Fixed(320f) },
            Columns = Some(Seq(new Column<Key>(new Key.Named("name"), "Name") { Text = Some<Func<Key, string>>(static key => key.Identifier) })),
            Lifted = Some<Func<Seq<Seq<Key>>, DataTransfer>>(static _ => "own"),
            Dropped = Some(Drop.Of<string>((text, _, _) => Observe(dropped)(text))),
        };
        View folder = new View.Flex(PhysicalAxis.Vertical, materials.Grown()) {
            Behavior = Behavior.None with { Drop = Drop.Of<Seq<FileSystemInfo>>((_, _, _) => Observe(dropped)("files")) },
        };
        Mount mount = ui.Open(folder, new SKSize(480f, 320f));
        (SKRect from, SKRect to) = (Framed(mount, keys[0]), Framed(mount, keys[1]));
        SKPoint target = new(to.MidX, to.MidY);

        _ = Dispatch(mount, (Pointer(EditPhase.Begin, new SKPoint(from.MidX, from.MidY)), 10, None), (Pointer(EditPhase.Preview, target), 40, None),
            (Pointer(EditPhase.Commit, target), 70, None), (new InputEvent.Drop(EditPhase.Commit, target, "elsewhere"), 100, None));

        Assert.Equal("elsewhere", Assert.Single(dropped.Value));
    }
}
