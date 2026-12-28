using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Forms;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FormTests(RasterFixture raster) {
    internal sealed record Gauge(double Amount);

    internal sealed record Extent(double X, double Y, double Z);

    internal sealed record Scaled(Extent Scale);

    internal sealed record Exposed(double Exposure, string Note, string Opacity);

    internal sealed record Lamp(double Power, Extent Position);

    internal sealed record Shelf(Seq<string> Timbers);

    internal sealed record Workshop(Shelf Shelf);

    private static readonly SKSize s_size = new(320f, 200f);

    private static Snapshot<T> Held<T>(T state) where T : notnull => new([state], static (_, _) => unitIO);

    private static Bound<SessionLayout> Remembered(SessionLayout layout, Func<Edit<SessionLayout>, IO<Unit>>? edited = null)
        => new(Pane, nameof(SessionLayout), Some(layout), edited ?? (static _ => unitIO)) { Settable = true };

    // --- [DERIVATION]

    [Fact]
    public void AFormGivenNoGroupsShowsEveryMemberOfItsRecordAndOneGivenNoneShowsNothing() {
        Form<Lamp> derived = new(Held(new Lamp(40d, new Extent(1d, 2d, 3d))));

        Seq<string> texts = Texts(Flattened(derived, raster.Context)).Strict();
        Assert.All<string>(["Power", "Position", "X", "Y", "Z"], name => Assert.Contains(name, texts, StringComparer.Ordinal));
        Assert.Empty(Texts(Flattened(derived with { Groups = [] }, raster.Context)));
    }

    // --- [ROWS]

    [Fact]
    public void AFieldRefusalReadsOnceInPlaceOfItsCaptionAndTheControlKeepsItsName() {
        Error refusal = Error.New("Up to 8.00. Enter takes it");
        Property<Gauge, double> amount = Property.Of(static (Gauge gauge) => gauge.Amount);
        Form<Gauge> plain = new(new Snapshot<Gauge>([new Gauge(3d)], static (_, _) => unitIO), [new Group<Gauge>(new Field<Gauge, double>(amount))]);
        Form<Gauge> refused = plain with { State = plain.State with { Refused = HashMap((amount.Key, refusal)) } };
        Seq<AccessibilityNode> nodes = raster.Open(refused, new SKSize(320f, 200f)).Accessibility[Pane].Flattened;
        AccessibilityNode note = Assert.Single(nodes, node => node.Properties.StatusText == Some(refusal.Message));
        AccessibilityNode control = Assert.Single(nodes, node => node.Properties.ErrorMessage == Some(note.Key));

        Assert.Contains(amount.Name, Texts(Flattened(plain, raster.Context)), StringComparer.Ordinal);
        Assert.DoesNotContain(amount.Name, Texts(Flattened(refused, raster.Context)), StringComparer.Ordinal);
        Assert.Equal(Some(amount.Name), control.Properties.Label);
        Assert.Equal(Some(refusal.Message), note.Text().Content);
    }

    [Fact]
    public void AFieldControlPointsToTheCaptionThatNamesItAndTheCaptionReadsNoSecondName() {
        Property<Gauge, double> amount = Property.Of(static (Gauge gauge) => gauge.Amount);
        Form<Gauge> form = new(new Snapshot<Gauge>([new Gauge(3d)], static (_, _) => unitIO), [new Group<Gauge>(new Field<Gauge, double>(amount))]);
        Seq<AccessibilityNode> nodes = raster.Open(form, new SKSize(320f, 200f)).Accessibility[Pane].Flattened;
        AccessibilityNode control = Assert.Single(nodes, static node => node.Properties.LabelledBy.IsSome);
        AccessibilityNode caption = Assert.Single(nodes, node => Some(node.Key) == control.Properties.LabelledBy);

        Assert.Equal(Some(amount.Name), control.Properties.Label);
        Assert.Equal(AccessibilityRole.Text, caption.Role);
        Assert.True(caption.Properties.Label.IsNone);
    }

    [Fact]
    public void EditingOneLinkedComponentPreservesBothRatios() {
        Scaled held = new(new Extent(2d, 4d, 6d));
        Atom<Seq<Edit<Scaled>>> edits = Atom(Seq<Edit<Scaled>>());
        Property<Scaled, Extent> scale = Property.Of<Scaled, Extent>(static model => model.Scale);
        Form<Scaled> form = new(new Snapshot<Scaled>([held], (_, edit) => Observe(edits)(edit)), new Group<Scaled>(new Field<Scaled, Extent>(scale)));
        BuildContext context = raster.Context with { Layout = Some(Remembered(new SessionLayout(Pane) { Linked = [scale.Key] })) };

        Seq<View> drawn = Flattened(form.Build(context), context);
        Assert.Single(drawn.OfType<Slider<Extent>>().DistinctBy(static bar => bar.Value.Key)).Value.Write(EditPhase.Commit, new Extent(6d, 4d, 6d)).Run();
        Assert.Equal(new Extent(6d, 12d, 18d), edits.Value.Last.ToFin(Fault.Of(SkiaReason.Missing, scale.Key))
            .Bind(edit => edit.Change(held)).Map(static model => model.Scale).ThrowIfFail());
    }

    [Fact]
    public void AStyleAroundAFormPutsEveryLabelAboveItsControlAndARowTakesItsOwnBack() {
        Field<Exposed, string> note = Row.Of(static (Exposed state) => state.Note);
        Field<Exposed, string> opacity = Row.Of(static (Exposed state) => state.Opacity).Styled(row: static row => row with { Placement = LabelPlacement.Beside });
        View styled = new Form<Exposed>(Held(new Exposed(0d, "sky", "clear")), new Group<Exposed>(note, opacity))
            .Styled(new FormStyle { Rows = [static row => row with { Placement = LabelPlacement.Above }] });
        Seq<AccessibilityNode> nodes = raster.Open(styled, s_size).Accessibility[Pane].Flattened;
        (SKRect Label, SKRect Control) Placed(string name) {
            AccessibilityNode control = Assert.Single(nodes, node => node.Properties.LabelledBy.IsSome && node.Properties.Label == Some(name));
            return (Assert.Single(nodes, node => Some(node.Key) == control.Properties.LabelledBy).Frame, control.Frame);
        }

        (SKRect above, SKRect below) = Placed(note.Member.Name);
        (SKRect first, SKRect second) = Placed(opacity.Member.Name);
        Assert.True(above.Bottom <= below.Top);
        Assert.True(first.Right <= second.Left);
    }

    [Fact]
    public void ARowLeavesItsNameAndItsRefusalToASliderThatShowsThem() {
        Error refusal = Error.New("Up to 8.00. Enter takes it");
        Field<Gauge, double> amount = Row.Of(static (Gauge state) => state.Amount) with { Name = "Light" };
        Form<Gauge> form = new(Held(new Gauge(3d)), new Group<Gauge>(amount));
        Seq<AccessibilityNode> Nodes(Form<Gauge> shown)
            => raster.Open(shown.Styled(new SliderStyle { Caption = CaptionPlace.Above }), s_size).Accessibility[Pane].Flattened
                .Filter(static node => node.Role == AccessibilityRole.Text || node.Role == AccessibilityRole.Status);
        string Said(AccessibilityNode node) => node.Properties.StatusText.IfNone(() => node.Text().Content.IfNone(""));

        Assert.Single(Nodes(form), node => string.Equals(Said(node), "Light", StringComparison.Ordinal));
        Assert.Single(Nodes(form with { State = form.State with { Refused = HashMap((amount.Member.Key, refusal)) } }), node => string.Equals(Said(node), refusal.Message, StringComparison.Ordinal));
    }

    [Fact]
    public void AStepStripSamplesTheMiddleOfEachUsualIntervalWithoutEditingTheField() {
        Scale scale = Scale.Free.Within(0d, 40d) with { Usual = Some((4d, 12d)) };
        Exposed initial = new(29d, "Sample", "clear");
        Atom<Seq<Edit<Exposed>>> writes = Atom(Seq<Edit<Exposed>>());
        Field<Exposed, double> field = new Field<Exposed, double>(Property.Of(static (Exposed item) => item.Exposure) with {
            Domain = _ => new Domain<double>.Measured(scale),
        }).Sampled(Some<(int Count, Func<Exposed, Option<ItemPicture>> Picture)>((4, static item =>
            Some<ItemPicture>(new ItemPicture.Drawn(new View.Mark(new Figure.Points([new Vector2((float)item.Exposure, 0f)])))))));
        Form<Exposed> form = new(new Snapshot<Exposed>([initial], (_, edit) => Observe(writes)(edit)), new Group<Exposed>(field));
        Slider<double> slider = Assert.Single(Flattened(form, raster.Context).OfType<Slider<double>>());
        float[] patches = [.. slider.Behind.Bind(view => Flattened(view, raster.Context)).OfType<View.Mark>()
            .Select(static mark => mark.Figure).OfType<Figure.Points>().SelectMany(static dots => dots.At).Select(static dot => dot.X)];

        Assert.Equal([5f, 7f, 9f, 11f], patches);
        Assert.Empty(writes.Value);
    }

    // --- [MEMORY]

    [Fact]
    public void AFoldedGroupOpensWhenOnlyWhatItsPaneRemembersChanges() {
        Group<Exposed> advanced = new(Row.Of(static (Exposed state) => state.Note)) { Name = "Advanced", Folded = true };
        Form<Exposed> form = new(Held(new Exposed(0d, "sky", "clear")), advanced);
        PaneContent Paned(params Seq<Key> unfolded)
            => new(Pane, new Place.Floating(UnitPoint.Start), Tier.Panel, form) { Width = Sizing.Fill, Layout = Some(Remembered(new SessionLayout(Pane) { Unfolded = toHashSet(unfolded) })) };
        Mount folded = raster.Over(new Stage(SKRect.Create(s_size), 1f)).Show([Paned()], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Mount opened = folded.Show([Paned(advanced.Key.ToSeq())], NodaTime.Duration.FromMilliseconds(1)).ThrowIfFail().Next;

        Assert.DoesNotContain(folded.Accessibility[Pane].Flattened, static node => node.Properties.Label == Some("Note"));
        Assert.Contains(opened.Accessibility[Pane].Flattened, static node => node.Properties.Label == Some("Note"));
    }

    [Fact]
    public void AFoldedGroupStandsOpenWhereNothingRemembersIt() {
        Group<Exposed> advanced = new(Row.Of(static (Exposed state) => state.Note)) { Name = "Advanced", Folded = true };

        Assert.Contains("Note", Texts(Flattened(new Form<Exposed>(Held(new Exposed(0d, "sky", "clear")), advanced), raster.Context)), StringComparer.Ordinal);
    }

    // --- [SEARCH]

    [Fact]
    public void WordsTypedInTheFieldOfAFormStayWithItsPaneAndLeaveTheRowsThatAnswer() {
        Atom<SessionLayout> layout = Atom(new SessionLayout(Pane));
        Form<Exposed> form = new(Held(new Exposed(0d, "sky", "clear")),
            new Group<Exposed>(Row.Of(static (Exposed state) => state.Note), Row.Of(static (Exposed state) => state.Opacity))) { Searchable = true };
        Seq<View> Drawn() => Flattened(form, raster.Context with {
            Layout = Some(Remembered(layout.Value, edit => layout.SwapIO(held => edit.Change(held).IfFail(held)).Map(static _ => unit))),
        });

        _ = Assert.Single(Drawn().OfType<TextField>(), static field => field.Kind == ControlKind.Search).Value.Write(EditPhase.Commit, "opac").Run();

        Seq<string> texts = Texts(Drawn());
        Assert.Contains("Opacity", texts, StringComparer.Ordinal);
        Assert.DoesNotContain("Note", texts, StringComparer.Ordinal);
    }

    [Fact]
    public void SearchingAValueRevealsItsFoldedGroupWithoutKeepingAnUnrelatedField() {
        BuildContext context = raster.Context;
        Snapshot<Exposed> state = new([new Exposed(42d, "secret-token", "full")], static (_, _) => unitIO);
        Field<Exposed, double> exposure = new(Property.Of<Exposed, double>(static model => model.Exposure));
        Group<Exposed> general = new(exposure, new Field<Exposed, string>(Property.Of<Exposed, string>(static model => model.Opacity)));
        Group<Exposed> advanced = new(new Field<Exposed, string>(Property.Of<Exposed, string>(static model => model.Note))) { Name = "Advanced", Folded = true };

        Form<Exposed> filtered = new(state, general, advanced) { Filter = Search.Of("secret") };
        Seq<string> texts = Texts(Flattened(filtered.Build(context), context));
        Assert.Contains("Advanced", texts, StringComparer.Ordinal);
        Assert.Contains("Note", texts, StringComparer.Ordinal);
        Assert.DoesNotContain("Opacity", texts, StringComparer.Ordinal);
    }

    [Theory]
    [InlineData("oak", "Bog oak")]
    [InlineData("nothing", "")]
    public void TheFirstResultOfASearchIsTheItemThatAnswersAndNothingRunsWithoutOne(string words, string expected) {
        Atom<Seq<string>> opened = Atom(Seq<string>());
        Items<Shelf, string> timbers = Row.Each(static (Shelf state) => state.Timbers) with {
            Activated = Some<Func<Shelf, string, IO<Unit>>>((_, timber) => Observe(opened)(timber)),
        };
        Form<Shelf> form = new(Held(new Shelf(["Ash", "Bog oak", "White oak"])), new Group<Shelf>(timbers)) { Filter = Search.Of(words) };

        _ = form.First(raster.Context).Map(static run => run.Run());

        Assert.Equal(expected, string.Concat(opened.Value));
    }

    // --- [LISTS]

    [Fact]
    public void ARowOfItemsKeepsEveryChangeMadeToItsListInsideALargerState() {
        Atom<Seq<string>> dropped = Atom(Seq<string>());
        Items<Shelf, string> timbers = Row.Each(static (Shelf state) => state.Timbers)
            .Styled(static (_, list) => list with { Lifted = Some<Func<Seq<Seq<string>>, DataTransfer>>(static moving => string.Join(", ", moving.Flatten())) })
            .Styled((state, list) => list with { Dropped = Some(Drop.Of<string>((text, _, _) => Observe(dropped)($"{text} beside {state.Timbers.Count}"))) });
        Group<Workshop> shelf = new Group<Shelf>(timbers).Under(Property.Of(static (Workshop state) => state.Shelf));
        Form<Workshop> form = new(Held(new Workshop(new Shelf(["Ash", "Yew"]))), shelf);

        CollectionView<string> list = Assert.Single(Flattened(form, raster.Context).OfType<CollectionView<string>>());
        _ = Assert.Single(list.Dropped.ToSeq()).Accepted("Oak", None, Placement.After).ThrowIfFail().Run();

        Assert.Equal("Ash, Yew", Assert.Single(list.Lifted.ToSeq())([["Ash"], ["Yew"]]).Value);
        Assert.Equal<string>(["Oak beside 2"], dropped.Value);
    }

    // --- [ARRANGEMENTS]

    [Fact]
    public void HoveringAnOfferedFramePreviewsItsChangeAndLeavingCancelsWithoutCommitting() {
        Atom<Seq<Edit<Exposed>>> log = Atom(Seq<Edit<Exposed>>());
        Exposed original = new(-1d, "cover", "full");
        Command<Exposed>.Choose<double> stops = Row.Choose<Exposed, double>("Exposure", static _ => [-2d, 0d, 2d],
            static (value, stop) => value with { Exposure = stop }).Styled(arrangement: Some<Arrangement>(new Arrangement.Frames())) with {
            Face = static (_, stop) => new Item<double>(stop switch { < 0d => "Dark", > 0d => "Bright", _ => "Neutral" }),
        };
        Form<Exposed> form = new(new Snapshot<Exposed>([original], (_, edit) => Observe(log)(edit)), new Group<Exposed>(stops));
        Mount start = raster.Open(form, new SKSize(560f, 280f));
        SKRect bright = Assert.Single(start.Accessibility[Pane].Flattened, static node => node.Properties.Label == Some("Bright")).Frame;
        _ = Dispatch(start, (new InputEvent.Hover(Some(new SKPoint(bright.MidX, bright.MidY))), 5, None),
            (new InputEvent.Hover(Some(new SKPoint(bright.MidX + 1f, bright.MidY))), 10, None),
            (new InputEvent.Hover(None), 20, None));

        Assert.Equal<EditPhase>([EditPhase.Preview, EditPhase.Cancel], log.Value.Map(static edit => edit.Phase));
        Assert.Equal(original with { Exposure = 2d }, log.Value[0].Change(original).ThrowIfFail());
    }

    [Theory]
    [InlineData(0d, "clear, sky.")]
    [InlineData(1d, "clear, bright, sky.")]
    public void AReorderedSentenceKeepsSeparatorsOnlyBetweenVisibleClauses(double exposure, string expected) {
        Group<Exposed> phrase = new Group<Exposed>(
            new Display<Exposed, View>(static (item, _) => Some<View>(new View.Text(item.Note))) { Name = nameof(Exposed.Note) },
            new Display<Exposed, View>(static (_, _) => Some<View>(new View.Text("bright"))) { Name = nameof(Exposed.Exposure), Shown = static item => item.Exposure is not 0d },
            new Display<Exposed, View>(static (item, _) => Some<View>(new View.Text(item.Opacity))) { Name = nameof(Exposed.Opacity) }) {
            Template = Some($"{{{nameof(Exposed.Opacity)}}}, {{{nameof(Exposed.Exposure)}}}, {{{nameof(Exposed.Note)}}}."),
        }.Styled(arrangement: Some<Arrangement>(new Arrangement.Sentence { Separator = ", ", End = "." }));
        Form<Exposed> form = new(new Snapshot<Exposed>([new Exposed(exposure, "sky", "clear")], static (_, _) => unitIO), phrase);

        Assert.Equal(expected, string.Concat(Texts(Flattened(form, raster.Context))));
    }
}
