using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Controls.Sequences;
using Rasm.Skia.Controls.SourceCode;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Graph;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Skia.Typography;
using Rasm.Testing;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;

namespace Rasm.Skia.Tests.Controls;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ControlsTests(RasterFixture ui) {
    [DefaultProperty(nameof(Value))]
    internal sealed record Strength([property: System.ComponentModel.DataAnnotations.Range(-10d, 10d)] double Value,
        [property: System.ComponentModel.DataAnnotations.Range(-1d, 1d)] float Least, Option<Key> Follows);

    internal sealed record Weighted(Strength Amount);

    private sealed record TableRow(Key Key, string Name, string Group);

    private sealed record TreeItem(string Name, Seq<TreeItem> Children);

    private sealed record ClipItem(string Id, Cue Cue);

    internal sealed record Tagged(string Name, [property: System.ComponentModel.DataAnnotations.Key] string Code);

    internal sealed record Catalogued(Seq<Tagged> Rows) {
        public Seq<Key> Chosen { get; init; }
    }

    internal sealed record Extent(double X, double Y, double Z);

    internal sealed record Scaled(Extent Scale);

    internal sealed record Exposed(double Exposure, string Note, string Opacity);

    internal sealed record Switched(bool On);

    private static readonly Key s_current = new Key.Named("current");

    private static bool Shows(AccessibilityNode node, Key key)
        => node.Key is Key.Path { Segments: var path }
            && path.Last == Some(key) && !path.Init.Exists(segment => segment == key);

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

    private static Seq<string> Texts(Seq<View> views) => toSeq(views.OfType<View.Text>().Select(static text => text.Content));

    private static Bound<T> Measured<T>(T value, Scale scale) where T : notnull
        => new(new Key.Named("bar"), "Bar", Some(value), static _ => unitIO) { Domain = new Domain<T>.Measured(scale), Settable = true };

    private static Part.Drag<T> Dragged<T>(Slider<T> bar, Context context) where T : notnull => Flattened(bar, context).Choose(static view => view.Behavior.Part).OfType<Part.Drag<T>>().First();

    private static T Moved<T>(Part.Drag<T> drag, T value, uint thumb, float share) where T : notnull
        => drag.Grips.Moved(value, [new Grip(new Key.Ordinal(thumb), new Vector2(share, 0.5f))], KeyModifiers.None).Value;

    // --- [BARS]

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

    [Fact]
    public void ScaleMarksTickAcrossTheBandOfTheBarAndNotItsWholeTrack() {
        Scale scale = new Scale(new Notation.Number(1)).Within(0d, 8d) with { Landmarks = [new Landmark(2d, "2"), new Landmark(6d, "6")] };
        AxisRange band = AxisRange.Validated(0.3f, 0.7f).ThrowIfFail();
        Slider<double> bar = new(Measured(4d, scale)) { Band = band };

        Seq<Seq<Vector2>> ticks = toSeq(Flattened(bar, ui.Context).OfType<View.Mark>())
            .Filter(static mark => mark.Style.Role == Some(StyleRole.Grid))
            .Choose(static mark => mark.Figure is Figure.Path { Vertices: var points } ? Some(points) : None).Strict();

        Assert.Equal<Vector2>([new(0.25f, 0.3f), new(0.25f, 0.7f), new(0.75f, 0.3f), new(0.75f, 0.7f)], ticks.Flatten());
    }

    [Fact]
    public void AFieldRefusalReadsOnceInPlaceOfItsCaptionAndTheControlKeepsItsName() {
        Error refusal = Error.New("Up to 8.00. Enter takes it");
        Property<Gauge, double> amount = Property.Of(static (Gauge gauge) => gauge.Amount);
        Form<Gauge> plain = new(new Snapshot<Gauge>([new Gauge(3d)], static (_, _) => unitIO), [new Group<Gauge>(new Field<Gauge, double>(amount))]) {
            Layout = new SessionLayout(amount.Key),
        };
        Form<Gauge> refused = plain with { State = plain.State with { Refused = HashMap((amount.Key, refusal)) } };
        Seq<AccessibilityNode> nodes = ui.Open(refused, new SKSize(320f, 200f)).Spoken[RasterFixture.Pane].Flattened;
        AccessibilityNode note = Assert.Single(nodes, node => node.Spoken.StatusText == Some(refusal.Message));
        AccessibilityNode control = Assert.Single(nodes, node => node.Spoken.Relations.Bind(static relations => relations.ErrorMessage) == Some(note.Key));

        Assert.Contains(amount.Name, Texts(Flattened(plain, ui.Context)), StringComparer.Ordinal);
        Assert.DoesNotContain(amount.Name, Texts(Flattened(refused, ui.Context)), StringComparer.Ordinal);
        Assert.Equal(Some(amount.Name), control.Spoken.Label);
    }

    [Fact]
    public void AFieldControlPointsToTheCaptionThatNamesItAndTheCaptionReadsNoSecondName() {
        Property<Gauge, double> amount = Property.Of(static (Gauge gauge) => gauge.Amount);
        Form<Gauge> form = new(new Snapshot<Gauge>([new Gauge(3d)], static (_, _) => unitIO), [new Group<Gauge>(new Field<Gauge, double>(amount))]) {
            Layout = new SessionLayout(amount.Key),
        };
        Seq<AccessibilityNode> nodes = ui.Open(form, new SKSize(320f, 200f)).Spoken[RasterFixture.Pane].Flattened;
        AccessibilityNode control = Assert.Single(nodes, static node => node.Spoken.LabelledBy.IsSome);
        AccessibilityNode caption = Assert.Single(nodes, node => Some(node.Key) == control.Spoken.LabelledBy);

        Assert.Equal(Some(amount.Name), control.Spoken.Label);
        Assert.Equal(AccessRole.Text, caption.Role);
        Assert.True(caption.Spoken.Label.IsNone);
    }

    private sealed record Gauge(double Amount);

    // --- [COMMANDS]

    [Fact]
    public void PrintingAValidInterfaceIncludesItsToolWithoutRepeatingValidation() {
        Interface<int> declared = new(new Tool<int>("Exposure"));

        Assert.Contains("Exposure", declared.ToString(), StringComparison.Ordinal);
    }

    private static readonly Fault<SkiaReason> s_refusal = Fault.Of(SkiaReason.Missing, RasterFixture.Pane);

    public static TheoryData<Command<int>, int[]> RefusedCommands
        => new() {
            { new Update<int>(static target => target is 0 ? target : s_refusal) { Name = "Export", Help = "Write a copy" }, [0, 1] },
            { new Operation<int>(static target => target is 0 ? Fin.Succ(unitIO) : s_refusal) { Name = "Export", Help = "Write a copy" }, [0, 1] },
        };

    [Theory]
    [MemberData(nameof(RefusedCommands), DisableDiscoveryEnumeration = true)]
    public void AToolbarButtonRefusedByAnyTargetSpeaksTheRefusalInPlaceOfItsHelpAndOffersNoAction(Command<int> command, int[] targets) {
        Toolbar<int> strip = new([command], new Snapshot<int>([.. targets], static (_, _) => unitIO));

        View button = Assert.Single(Assert.IsType<View.Overflowing>(strip.Drawn(ui.Context)).Views);
        Assert.Equal(Some(s_refusal.Message), button.Spoken.Help);
        Assert.Empty(button.Behavior.Part.ToSeq());
    }

    [Fact]
    public void AnOperationPreparesOneActionPerTargetAndRunsThemOnlyOnPress() {
        Atom<Seq<int>> ran = Atom(Seq<int>());
        Atom<Seq<int>> prepared = Atom(Seq<int>());
        Operation<int> operation = new(target => {
            _ = prepared.Swap(prior => prior.Add(target));
            return Observe(ran)(target);
        });
        View button = Form.Button(operation, new Snapshot<int>([3, 5], static (_, _) => unitIO));

        Assert.Equal<int>([3, 5], prepared.Value);
        Assert.Empty(ran.Value);
        _ = Assert.IsType<Part.Press>(Assert.Single(button.Behavior.Part.ToSeq())).Run(SKRect.Empty).Run();
        Assert.Equal<int>([3, 5], ran.Value);
    }

    [Fact]
    public void ACheckedMenuFlagSpeaksAsACheckedBoxWithoutAnExpansionState() {
        Property<Switched, bool> on = Property.Of(static (Switched model) => model.On);
        Group<Switched> section = new(new Field<Switched, bool>(on)) { Name = "Display" };
        Menu<Switched> menu = new([section], new Snapshot<Switched>([new Switched(On: true)], static (_, _) => unitIO));

        Seq<AccessibilityNode> nodes = ui.Open(menu, new SKSize(240f, 160f)).Spoken[RasterFixture.Pane].Flattened;
        AccessibilityNode heading = Assert.Single(nodes, static node => node.Role == AccessRole.Heading);
        AccessibilityNode box = Assert.Single(nodes, static node => node.Role == AccessRole.CheckBox);
        Assert.True(box.Phase.Has(StyleState.Chosen));
        Assert.True(box.Spoken.Expanded.IsNone);
        Assert.True(box.Frame.Top >= heading.Frame.Bottom);
        Assert.True(box.Frame.Height >= ui.Solved.Control);
    }

    [Fact]
    public void TabsTooNarrowForEveryItemKeepTheChosenOneAndOfferTheRest() {
        Seq<Key> items = [new Key.Named("one"), new Key.Named("two"), new Key.Named("three"), new Key.Named("four")];
        Key active = items[2];
        Tabs tabs = new(items, static key => new Item<Key>(key.Identifier), new Bound<Key>(new Key.Named("tabs"), "Tabs", Some(active), static _ => unitIO));

        Seq<AccessibilityNode> shown = ui.Open(tabs, new SKSize(90f, 80f)).Spoken[RasterFixture.Pane].Flattened;
        Assert.Contains(shown, node => Shows(node, active));
        Assert.True(items.Exists(item => !shown.Exists(node => Shows(node, item))));
        Assert.Contains(shown, static node => node.Role == AccessRole.PopUpButton);
    }

    [Fact]
    public void ConfirmingTheFinalStepCannotFinishWithAnEarlierRefusal() {
        Key first = new Key.Ordinal(0u);
        Key last = new Key.Ordinal(1u);
        Atom<Seq<Unit>> finished = Atom(Seq<Unit>());
        Steps flow = new([
            new Step(first, "Check", new View.Layers()) { Valid = Fault.Of(SkiaReason.Missing, first) },
            new Step(last, "Finish", new View.Layers()),
        ], new Bound<Key>(s_current, "Current", Some(last), static _ => unitIO), Observe(finished)(unit));
        Mount shown = ui.Open(flow, new SKSize(360f, 180f));
        AccessibilityNode done = Assert.Single(shown.Spoken[RasterFixture.Pane].Flattened,
            static node => node.Role == AccessRole.Button && node.Phase.Has(StyleState.Primary));

        _ = Dispatch(shown, (new InputEvent.Perform(Act.Confirm, new Target.Element(done.Key)), 1, None));

        Assert.True(done.Phase.Has(StyleState.Disabled));
        Assert.Empty(finished.Value);
    }

    // --- [ROWS]

    [Fact]
    public void NumericCollationBreaksTiesWithinEachGroup() {
        Context context = ui.Context;
        Key nameCol = new Key.Named("name");
        Key groupCol = new Key.Named("group");
        Seq<TableRow> items = [
            new(new Key.Ordinal(0u), "item 10", "B"),
            new(new Key.Ordinal(1u), "item 20", "A"),
            new(new Key.Ordinal(2u), "item 2", "B"),
        ];
        Seq<Column<TableRow>> columns = [
            new(nameCol, nameof(TableRow.Name)) { Text = Some<Func<TableRow, string>>(static row => row.Name) },
            new(groupCol, nameof(TableRow.Group)) { Text = Some<Func<TableRow, string>>(static row => row.Group) },
        ];
        Table<TableRow> table = new(new Content<Seq<TableRow>>.Ready(items), static row => row.Key, columns) {
            Sort = new Bound<Seq<(Key Column, ListSortDirection Direction)>>(new Key.Named("sort"), "Sort",
                Some(Seq((groupCol, ListSortDirection.Ascending), (nameCol, ListSortDirection.Ascending))), static _ => unitIO),
        };

        Seq<View> drawn = Flattened(table.Drawn(context), context);
        View.List body = Assert.Single(drawn.OfType<View.List>());
        Assert.Equal<Key>([items[1].Key, items[2].Key, items[0].Key], body.Keys);
    }

    [Fact]
    public void AThirdHeaderPressRemovesTheSort() {
        Key colA = new Key.Named("a");
        const string Title = "Alpha";
        Atom<Seq<Edit<Seq<(Key Column, ListSortDirection Direction)>>>> sorts = Atom(Seq<Edit<Seq<(Key Column, ListSortDirection Direction)>>>());
        Func<View> draw = () => new Table<TableRow>(new Content<Seq<TableRow>>.Ready([new(new Key.Ordinal(0u), "one", "g")]), static row => row.Key,
            [new Column<TableRow>(colA, Title) { Width = new Sizing.Fixed(new Metric.Points(120f)), Text = Some<Func<TableRow, string>>(static row => row.Name) }]) {
            Sort = new Bound<Seq<(Key Column, ListSortDirection Direction)>>(new Key.Named("sort"), "Sort", Some(Latest(sorts, [])), Observe(sorts)) { Settable = true },
        };

        Mount mount = ui.Open(draw(), new SKSize(400f, 300f));
        SKRect header = Assert.Single(mount.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, colA) && node.Spoken.Label == Some(Title)).Frame;
        SKPoint center = new(header.MidX, header.MidY);

        _ = Dispatch(mount, (Pointer(EditPhase.Begin, center), 10, None), (Pointer(EditPhase.Commit, center), 20, Some(draw)),
            (Pointer(EditPhase.Begin, center), 30, None), (Pointer(EditPhase.Commit, center), 40, Some(draw)),
            (Pointer(EditPhase.Begin, center), 50, None), (Pointer(EditPhase.Commit, center), 60, None));

        Assert.Equal<Seq<(Key Column, ListSortDirection Direction)>>([[(colA, ListSortDirection.Ascending)], [(colA, ListSortDirection.Descending)], []],
            sorts.Value.Filter(static edit => edit.Phase == EditPhase.Commit).Map(static edit => edit.Change([]).ThrowIfFail()));
    }

    [Fact]
    public void FilteringAnOutlineKeepsMatchingAncestorsAtTheirOriginalDepth() {
        TreeItem leafA = new("a", []);
        TreeItem leafB = new("b", []);
        TreeItem branch1 = new("branch-1", [leafA, leafB]);
        TreeItem leafC = new("c", []);
        TreeItem branch2 = new("branch-2", [leafC]);
        TreeItem root = new("root", [branch1, branch2]);

        HashSet<string> opened = ["root", "branch-1"];
        Seq<OutlineRow<TreeItem>> rows = OutlineRow<TreeItem>.Flatten(
            [root],
            static node => node.Children,
            static node => new Key.Named(node.Name),
            (node, _) => opened.Contains(node.Name),
            Some<Func<TreeItem, bool>>(static node => node.Name is "b" or "c"));

        Assert.Equal(
            Seq(("root", 0, DisclosureState.Open), ("branch-1", 1, DisclosureState.Open), ("b", 2, DisclosureState.Leaf), ("branch-2", 1, DisclosureState.Closed)),
            rows.Map(static row => (row.Item.Name, row.Depth, row.Disclosure)));
        Assert.Equal<Option<bool>>([true, true, None, false], rows.Map(static row => row.Disclosure.Expanded));
    }

    public static TheoryData<string, string, string[]> SearchHits
        => new() {
            { "cafe", "CAFÉ Latte", ["CAFÉ"] },
            { "r*me", "My Résumé File", ["R", "mé"] },
            { "cafe", "Espresso", [] },
        };

    [Theory]
    [MemberData(nameof(SearchHits))]
    public void SearchMarksOnlyTheMatchedCharactersWithoutRewritingTheSource(string query, string source, string[] expected) {
        Seq<Span> marked = Search.Of(query).Marked(source, CultureInfo.InvariantCulture);

        Assert.Equal(source, string.Concat(marked.Map(static span => span.Text)));
        Assert.Equal(expected, marked.Filter(static span => span.Role == Some(StyleRole.Mark)).Map(static span => span.Text), StringComparer.Ordinal);
    }

    // --- [TIMELINE]

    [Fact]
    public void MovingBothClipEndsTogetherUsesNeitherOldEndAsALimit() {
        Context context = ui.Context;
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(AxisRange.Validated(0f, 100f).ThrowIfFail()));
        Lens<ClipItem, Cue> timed = Lens<ClipItem, Cue>.New(static item => item.Cue, static value => item => item with { Cue = value });
        ClipItem clip = new("c1", new Cue.Clip(AxisRange.Validated(10f, 20f).ThrowIfFail()));
        ClipItem mark = new("p1", new Cue.Point(50f) { Role = StyleRole.Handle });
        Lane<ClipItem> lane = new(new Key.Named("lane"), "Audio", [clip, mark]);
        Timeline<ClipItem> timeline = new(plane, new Bound<Seq<Lane<ClipItem>>>(new Key.Named("lanes"), "Lanes", Some(Seq(lane)), static _ => unitIO) { Settable = true },
            static item => new Key.Named(item.Id), timed);

        Part.Drag<Seq<ClipItem>> handles = Flattened(timeline.Drawn(context), context).Choose(static view => view.Behavior.Part).OfType<Part.Drag<Seq<ClipItem>>>().First();

        (Seq<ClipItem> simultaneousRight, _) = handles.Grips.Moved(
            [clip, mark],
            [
                new Grip(new Key.Ordinal(1u), new Vector2(25f, 0.5f)),
                new Grip(new Key.Ordinal(2u), new Vector2(35f, 0.5f)),
            ],
            KeyModifiers.None);
        Assert.Equal(new Cue.Clip(AxisRange.Validated(25f, 35f).ThrowIfFail()), simultaneousRight[0].Cue);

        (Seq<ClipItem> simultaneousLeft, _) = handles.Grips.Moved(
            [clip, mark],
            [
                new Grip(new Key.Ordinal(2u), new Vector2(8f, 0.5f)),
                new Grip(new Key.Ordinal(1u), new Vector2(2f, 0.5f)),
            ],
            KeyModifiers.None);
        Assert.Equal(new Cue.Clip(AxisRange.Validated(2f, 8f).ThrowIfFail()), simultaneousLeft[0].Cue);
        Assert.Equal(mark, simultaneousLeft[1]);
    }

    [Fact]
    public void AnUnnamedReadOnlyTimelineSharesTheStripScrollWithoutAddingAVerticalScroller() {
        Context context = ui.Context;
        Seq<Key> strip = [new Key.Ordinal(1u), new Key.Ordinal(2u)];
        Timeline<ClipItem> timeline = Timeline.ReadOnly(new Key.Named("track"), "Lane", PlotPlane.Track.Unit(PhysicalAxis.Horizontal),
            Seq(new ClipItem("beat", new Cue.Point(0.5f))), static item => new Key.Named(item.Id), static item => item.Cue) with {
            Follows = Some(strip),
            Ends = Some(("Start", "End")),
        };
        Seq<View> views = Flattened(timeline, context);
        View.Scroll scroll = Assert.Single(views.OfType<View.Scroll>());
        Assert.Equal(PhysicalAxis.Horizontal, scroll.Axis);
        Assert.Equal(Some(strip), scroll.Follows);
        Assert.Equal(["Start", "End"], Texts(views).Filter(static label => label is "Start" or "End"), StringComparer.Ordinal);
    }

    // --- [GRAPH]

    [Fact]
    public void VerticalBranchesLeaveOneCellOfHorizontalClearance()
        => Gen.Int[32, 128].Sample(static width => {
            Key parent = new Key.Ordinal(0);
            Key first = new Key.Ordinal(1);
            Key second = new Key.Ordinal(2);
            Socket source = new(parent, parent);
            Seq<Wire> edges = [new(source, new Socket(first, first)), new(source, new Socket(second, second))];
            NodeGraph graph = new([new(parent, "Root"), new(first, "Left"), new(second, "Right")], new Vector2(width, 16f),
                new Part.Navigate(new Bound<PlotPlane>(parent, "View", Some<PlotPlane>(PlotPlane.Cartesian.Unit), static _ => unitIO))) {
                Flow = PhysicalAxis.Vertical,
                Wires = new Bound<Seq<Wire>>(parent, "Branches", Some(edges), static _ => unitIO),
            };

            HashMap<Key, Vector2> positions = graph.AutomaticPositions;
            Assert.Equal(2f * width, float.Abs(positions[first].X - positions[second].X), 1e-4f);
        }, iter: 24);

    [Fact]
    public void DroppingAWireReplacesOnlySingleInputsAndNeverCrossesPortTypes() {
        Context context = ui.Context;
        Key n1 = new Key.Named("n1");
        Key n2 = new Key.Named("n2");
        Key n3 = new Key.Named("n3");
        Key outPort = new Key.Named("out");
        Key inSingle = new Key.Named("in-single");
        Key inMany = new Key.Named("in-many");
        Key inOther = new Key.Named("in-other");

        Wire originalSingle = new(new Socket(n1, outPort), new Socket(n2, inSingle));
        Wire originalMany = new(new Socket(n1, outPort), new Socket(n2, inMany));
        Seq<Wire> wires = [originalSingle, originalMany];
        Atom<Seq<Edit<Seq<Wire>>>> rewired = Atom(Seq<Edit<Seq<Wire>>>());
        PlotPlane.Cartesian plane = new(new Axis.Linear(AxisRange.Validated(0f, 400f).ThrowIfFail()), new Axis.Linear(AxisRange.Validated(0f, 300f).ThrowIfFail()));
        PortType number = new(new Key.Named("number"));
        PortType text = new(new Key.Named("text"));
        Seq<GraphNode> nodes = [
            new(n1, n1.Identifier) { Outputs = [new Port(outPort, number)] },
            new(n2, n2.Identifier) {
                Inputs = [new Port(inSingle, number), new Port(inMany, number) { Limit = None }, new Port(inOther, text)],
            },
            new(n3, n3.Identifier) { Outputs = [new Port(outPort, number)] },
        ];
        NodeGraph Make(Seq<Wire> current)
            => new(nodes, new Vector2(80f, 24f), new Part.Navigate(new Bound<PlotPlane>(new Key.Named("view"), "View", Some<PlotPlane>(plane), static _ => unitIO))) {
                Wires = new Bound<Seq<Wire>>(new Key.Named("wires"), "Wires", Some(current), Observe(rewired)) { Settable = true },
            };

        Seq<View> graph = toSeq(Flattened(Make(wires).Drawn(context), context).Distinct<View>(System.Collections.Generic.ReferenceEqualityComparer.Instance));
        Transfer fromN3 = new Transfer.Keys([Seq(n3, outPort)]);
        Drop refused = Assert.Single(graph.Filter(view => view.Key == Some(inOther)).Bind(static view => view.Behavior.Drop.ToSeq()));
        Expect.FailedReason(refused.Accepted(fromN3, None, Placement.Inside), SkiaReason.Unfit);
        Seq<IO<Unit>> accepted = graph.Bind(static view => view.Behavior.Drop.ToSeq())
            .Choose(drop => drop.Accepted(fromN3, None, Placement.Inside).ToOption()).Strict();
        accepted.Iter(static effect => effect.Run());
        Seq<Seq<Wire>> changes = rewired.Value.Map(edit => edit.Change(wires).ThrowIfFail());
        Assert.Equal([[originalMany, new Wire(new Socket(n3, outPort), new Socket(n2, inSingle))],
            wires.Add(new Wire(new Socket(n3, outPort), new Socket(n2, inMany)))],
            changes.OrderBy(static change => change.Count));
    }

    [Fact]
    public void AGraphBoundToSomeNodePositionsStillDrawsEveryNode() {
        Context context = ui.Context;
        Key placed = new Key.Named("placed");
        Key free = new Key.Named("free");
        NodeGraph graph = new([new(placed, placed.Identifier), new(free, free.Identifier)], new Vector2(80f, 24f),
            new Part.Navigate(new Bound<PlotPlane>(RasterFixture.Pane, "View", Some<PlotPlane>(PlotPlane.Cartesian.Unit), static _ => unitIO))) {
            Positions = new Bound<HashMap<Key, Vector2>>(new Key.Named("positions"), "Positions", Some(HashMap((placed, Vector2.Zero))), static _ => unitIO) { Settable = true },
        };

        Seq<View> drawn = Flattened(graph.Drawn(context), context);
        Assert.All(Seq(placed, free), key => Assert.Contains(drawn, view => view.Key == Some(key)));
    }

    // --- [TEXT]

    [Fact]
    public void OutOfOrderDiffHunksStillAlignRowsAfterAnInsertionAndADeletion() {
        Context context = ui.Context;
        CodeView left = new(["anchor", "old", "middle", "removed", "tail"]) { Numbered = false };
        CodeView right = new(["anchor", "new", "inserted", "middle", "tail"]) { Numbered = false };
        Diff diff = new(left, right, [(3..4, 4..4), (1..2, 1..3)]);

        Seq<View.List> panes = toSeq(Flattened(diff, context).OfType<View.List>());
        Seq<string> Lines(View.List pane) => pane.Keys.Map(key => string.Concat(Texts(Flattened(pane.Element(key), context))));

        Assert.Equal<(string Left, string Right)>([
            ("anchor", "anchor"), ("old", "new"), ("", "inserted"), ("middle", "middle"), ("removed", ""), ("tail", "tail"),
        ], Lines(panes[0]).Zip(Lines(panes[1])).Select(static pair => (pair.First, pair.Second)));
    }

    [Theory]
    [InlineData("[Read](https://example.com/terms) and [Read](https://example.com/privacy)", new[] { "https://example.com/terms", "https://example.com/privacy" })]
    [InlineData("<user@example.org>", new[] { "mailto:user@example.org" })]
    public void ActivatingEachLinkFollowsItsOwnDestination(string markdown, string[] destinations) {
        Atom<Seq<Uri>> followed = Atom(Seq<Uri>());
        DocumentView document = new(markdown) { Followed = Some(Observe(followed)) };
        Seq<Part.Press> links = toSeq(Flattened(document, ui.Context).OfType<View.Text>()
            .SelectMany(static text => text.Spans).Where(static span => span.Role == Some(StyleRole.Link))
            .SelectMany(static span => span.Part.ToSeq()).OfType<Part.Press>());

        links.Iter(static link => link.Run(SKRect.Empty).Run());

        Assert.Equal(destinations.Select(static destination => new Uri(destination)), followed.Value);
    }

    [Theory]
    [InlineData(1d, "1 sheet for Ada")]
    [InlineData(3d, "3 sheets for Ada")]
    public void AParentCultureTranslationReordersNamedArgumentsAroundAPlural(double count, string expected) {
        Messages messages = new(static (culture, _) => culture.Equals(CultureInfo.GetCultureInfo("en"))
            ? Some("{count, plural, one {# sheet} other {# sheets}} for {owner}")
            : None);

        Assert.Equal(expected, messages.Write(CultureInfo.GetCultureInfo("en-GB"), "{owner} has {count}", ("owner", "Ada"), (nameof(count), count)));
    }

    // --- [QUANTITIES]

    [Theory]
    [InlineData(1, 0)]
    [InlineData(2, 1)]
    [InlineData(3, 3)]
    public void AClosedMeasurementLabelsEachDistinctEdgeOnce(int vertices, int edges) {
        Seq<Vector2> points = Seq(Vector2.Zero, Vector2.UnitX, Vector2.UnitY).Take(vertices);
        Part.Navigate navigation = new(new Bound<PlotPlane>(RasterFixture.Pane, "View", Some<PlotPlane>(PlotPlane.Cartesian.Unit), static _ => unitIO));
        SeriesViewer<Key> viewer = new(navigation, [], identity) {
            Tool = new ViewerTool.Measure(new Bound<Seq<Vector2>>(RasterFixture.Pane, "Measure", Some(points), static _ => unitIO)) { Closed = true },
        };

        Assert.Equal(edges, Flattened(viewer, ui.Context).OfType<View.Mark>().Count(static mark => mark.Figure is Figure.Label));
    }

    [Fact]
    public void AZeroSweepLeavesTheDialValueAloneWhenDragged() {
        Dial<double> dial = new(Measured(37d, Scale.Free.Within(0d, 100d))) { Sweep = Fraction.MinValue };
        Part.Drag<double> drag = Flattened(dial, ui.Context).Choose(static view => view.Behavior.Part).OfType<Part.Drag<double>>().First();

        Assert.Equal(37d, Moved(drag, 37d, 0u, 0.125f));
    }

    [Fact]
    public void AValueOutsideTheUsualRangeDoesNotStretchTheTrack() {
        Context context = ui.Context;
        Scale scale = Scale.Free.Within(-10d, 10d) with { Usual = Some((-4d, 4d)) };
        Part.Drag<double> bar = Dragged(new Slider<double>(Measured(9d, scale)), context);

        Gen.Int[0, 64].Sample(sample => Assert.Equal(sample / 8d - 4d, Moved(bar, 9d, 0u, sample / 64f), 1e-5d), threads: 1);
    }

    [Fact]
    public void AnUnboundedTrackMovesInBothDirectionsAroundItsCurrentValue() {
        Context context = ui.Context;
        Gen.Int[-40, 40].Select(Gen.Int[0, 1]).Sample((power, side) => {
            double value = double.ScaleB(side is 0 ? -1d : 1d, power);
            Part.Drag<double> bar = Dragged(new Slider<double>(Measured(value, Scale.Free)), context);

            double lower = Moved(bar, value, 0u, 0.25f);
            double upper = Moved(bar, value, 0u, 0.75f);
            Assert.True(double.IsFinite(lower) && lower < value && value < upper && double.IsFinite(upper));
        }, threads: 1);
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
        InputEvent.Perform confirm = new(Act.Confirm, new Target.Focused());
        Mount refused = Dispatch(shown,
            (new InputEvent.Perform(Act.Next, new Target.Focused()), 1, None),
            (new InputEvent.Pressed('9'), 2, None),
            (confirm, 3, None));
        Assert.DoesNotContain(changes.Value, static edit => edit.Phase == EditPhase.Commit);
        Mount next = cancel ? Dispatch(refused, (new InputEvent.Perform(Act.Cancel, new Target.Focused()), 4, None)) : refused;
        _ = Dispatch(next, (confirm, 5, None));

        Seq<double> committed = changes.Value.Filter(static edit => edit.Phase == EditPhase.Commit).Map(static edit => edit.Change(1d).ThrowIfFail());
        Assert.Equal<double>(cancel ? [] : [8d], committed);
    }

    [Theory]
    [InlineData("25%", 0d)]
    [InlineData("100%", 30d)]
    public void TypedPercentagesAreRelativeToTheRangeInsteadOfThePreviousValue(string text, double expected) {
        Context context = ui.Context;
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

    [Theory]
    [InlineData(new[] { 20d, 60d }, 0u, 0.83f, new[] { 60d, 60d })]
    [InlineData(new[] { 80d, 20d }, 1u, 0.92f, new[] { 80d, 80d })]
    [InlineData(new[] { 20d, 60d, 60d, 80d }, 1u, 0.75f, new[] { 20d, 60d, 60d, 80d })]
    [InlineData(new[] { 80d, 60d, 60d, 20d }, 2u, 0.75f, new[] { 80d, 60d, 60d, 20d })]
    public void AnOrderedThumbStopsAtTheNeighbourItIsDraggedTowardsInSequenceOrder(double[] values, uint thumb, float share, double[] expected) {
        Seq<double> held = toSeq(values);
        Part.Drag<Seq<double>> bar = Dragged(new Slider<Seq<double>>(Measured(held, Scale.Free.Within(0d, 100d))), ui.Context);

        Assert.Equal(toSeq(expected), Moved(bar, held, thumb, share));
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(-5d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void AnInvalidStepLeavesTheSliderContinuous(double badStep) {
        Context context = ui.Context;
        Slider<double> bar = new(Measured(42.5d, Scale.Free.Within(0d, 100d) with { Step = badStep }));
        Assert.Equal(55.25d, Moved(Dragged(bar, context), 42.5d, 0u, 0.5525f), 1e-4);
    }

    [Fact]
    public void EditingOneLinkedComponentPreservesBothRatios() {
        Context context = ui.Context;
        Scaled held = new(new Extent(2d, 4d, 6d));
        Atom<Seq<Edit<Scaled>>> edits = Atom(Seq<Edit<Scaled>>());
        Property<Scaled, Extent> scale = Property.Of<Scaled, Extent>(static model => model.Scale);
        Form<Scaled> form = new(new Snapshot<Scaled>([held], (_, edit) => Observe(edits)(edit)), new Group<Scaled>(new Field<Scaled, Extent>(scale))) {
            Layout = new SessionLayout(RasterFixture.Pane) { Linked = [scale.Key] },
        };

        Seq<View> drawn = Flattened(form.Drawn(context), context);
        Assert.Single(drawn.OfType<Slider<Extent>>().DistinctBy(static bar => bar.Value.Key)).Value.Write(EditPhase.Commit, new Extent(6d, 4d, 6d)).Run();
        Assert.Equal(new Extent(6d, 12d, 18d), edits.Value.Last.ToFin(Fault.Of(SkiaReason.Missing, scale.Key))
            .Bind(edit => edit.Change(held)).Map(static model => model.Scale).ThrowIfFail());
    }

    // --- [FORMS]

    [Fact]
    public void SearchingAValueRevealsItsFoldedGroupWithoutKeepingAnUnrelatedField() {
        Context context = ui.Context;
        Snapshot<Exposed> state = new([new Exposed(42d, "secret-token", "full")], static (_, _) => unitIO);
        Field<Exposed, double> exposure = new(Property.Of<Exposed, double>(static model => model.Exposure));
        Group<Exposed> general = new(exposure, new Field<Exposed, string>(Property.Of<Exposed, string>(static model => model.Opacity)));
        Group<Exposed> advanced = new(new Field<Exposed, string>(Property.Of<Exposed, string>(static model => model.Note))) { Name = "Advanced", Folded = true };

        Form<Exposed> filtered = new(state, general, advanced) { Layout = new SessionLayout(new Key.Named("form")), Filter = Search.Of("secret") };
        Seq<string> texts = Texts(Flattened(filtered.Drawn(context), context));
        Assert.Contains("Advanced", texts, StringComparer.Ordinal);
        Assert.Contains("Note", texts, StringComparer.Ordinal);
        Assert.DoesNotContain("Opacity", texts, StringComparer.Ordinal);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void MaskedValuesStayOutOfFormAndTableSearchAndCannotBeDraggedOrSpoken(bool byRule) {
        const string Secret = "swordfish";
        Property<Exposed, string> note = Property.Of<Exposed, string>(static model => model.Note) with {
            Domain = _ => new Domain<string>.Text(new TextRules { Secret = byRule }),
        };
        Field<Exposed, string> field = new(note) { Control = byRule ? ControlForm.Entry : ControlForm.Secret };
        Snapshot<Exposed> state = new([new Exposed(0d, Secret, "full")], static (_, _) => unitIO);
        Search filter = Search.Of(Secret);
        Form<Exposed> form = new(state, new Group<Exposed>(field)) { Layout = new SessionLayout(RasterFixture.Pane), Filter = filter };
        Table<Exposed> table = new(new Content<Seq<Exposed>>.Ready(state.Targets), static _ => s_current, [new Column<Exposed>(field)]) { Find = filter };

        Assert.Empty(Flattened(form, ui.Context).OfType<TextField>());
        Assert.Empty(Assert.Single(Flattened(table, ui.Context).OfType<View.List>()).Keys);
        Assert.All([state, state with { Locked = [note.Key] }], held => {
            TextField entry = Assert.IsType<TextField>(Form.Control(field, held));
            Assert.True(entry.Behavior.Lift.IsNone);
            Assert.True(entry.Spoken.Value.IsNone);
            View drawn = entry.Drawn(ui.Context);
            Assert.True(drawn.Behavior.Lift.IsNone);
            Assert.True(drawn.Style.Rules.Styles[StyleRole.Field].Face.Replacement.IsSome);
            Assert.DoesNotContain(ui.Open(entry, new SKSize(240f, 80f)).Spoken[RasterFixture.Pane].Flattened,
                static node => node.Spoken.Label == Some(Secret) || node.Spoken.Value.IsSome);
        });
    }

    [Fact]
    public void OpeningADateCalendarTitlesItWithTheCultureYearMonthPattern() {
        Context context = ui.Context;
        CultureInfo culture = context.Format.Culture;
        DateOnly day = new(2024, 3, 15);
        DateField<NodaTime.LocalDate> field = new(new Bound<NodaTime.LocalDate>(new Key.Named("date"), "Date", Some(NodaTime.LocalDate.FromDateOnly(day)), static _ => unitIO) {
            Settable = true,
        });
        View.Opening calendar = Assert.Single(Flattened(field, context).OfType<View.Opening>());

        Assert.Contains(day.ToString(culture.DateTimeFormat.YearMonthPattern, culture), Texts(Flattened(calendar.Opened.Value, context)), StringComparer.Ordinal);
    }

    [Fact]
    public void HoveringAnOfferedFramePreviewsItsChangeAndLeavingCancelsWithoutCommitting() {
        Atom<Seq<Edit<Exposed>>> log = Atom(Seq<Edit<Exposed>>());
        Exposed original = new(-1d, "cover", "full");
        Offer<Exposed, double> stops = Row.Choose<Exposed, double>("Exposure", static _ => [-2d, 0d, 2d],
            static (value, stop) => value with { Exposure = stop }) with {
            Face = static (_, stop) => new Item<double>(stop switch { < 0d => "Dark", > 0d => "Bright", _ => "Neutral" }),
            Arrangement = Some<Arrangement>(new Arrangement.Frames()),
        };
        Form<Exposed> form = new(new Snapshot<Exposed>([original], (_, edit) => Observe(log)(edit)), new Group<Exposed>(stops)) { Layout = new SessionLayout(RasterFixture.Pane) };
        Mount start = ui.Open(form, new SKSize(560f, 280f));
        SKRect bright = Assert.Single(start.Spoken[RasterFixture.Pane].Flattened, static node => node.Spoken.Label == Some("Bright")).Frame;
        _ = Dispatch(start, (new InputEvent.Hover(Some(new SKPoint(bright.MidX, bright.MidY))), 5, None),
            (new InputEvent.Hover(Some(new SKPoint(bright.MidX + 1f, bright.MidY))), 10, None),
            (new InputEvent.Hover(None), 20, None));

        Assert.Equal<EditPhase>([EditPhase.Preview, EditPhase.Cancel], log.Value.Map(static edit => edit.Phase));
        Assert.Equal(original with { Exposure = 2d }, log.Value[0].Change(original).ThrowIfFail());
    }

    [Fact]
    public void AStepStripSamplesTheMiddleOfEachUsualIntervalWithoutEditingTheField() {
        Scale scale = Scale.Free.Within(0d, 40d) with { Usual = Some((4d, 12d)) };
        Exposed initial = new(29d, "Sample", "clear");
        Atom<Seq<Edit<Exposed>>> writes = Atom(Seq<Edit<Exposed>>());
        Field<Exposed, double> field = new(Property.Of(static (Exposed item) => item.Exposure) with {
            Domain = _ => new Domain<double>.Measured(scale),
        }) {
            Steps = Some<(int Count, Func<Exposed, Option<ItemPicture>> Picture)>((4, static item =>
                Some<ItemPicture>(new ItemPicture.Drawn(new View.Mark(new Figure.Points([new Vector2((float)item.Exposure, 0f)])))))),
        };
        Form<Exposed> form = new(new Snapshot<Exposed>([initial], (_, edit) => Observe(writes)(edit)), new Group<Exposed>(field)) {
            Layout = new SessionLayout(RasterFixture.Pane),
        };
        Slider<double> slider = Assert.Single(Flattened(form, ui.Context).OfType<Slider<double>>());
        float[] patches = [.. slider.Behind.Bind(view => Flattened(view, ui.Context)).OfType<View.Mark>()
            .Select(static mark => mark.Figure).OfType<Figure.Points>().SelectMany(static dots => dots.At).Select(static dot => dot.X)];

        Assert.Equal([5f, 7f, 9f, 11f], patches);
        Assert.Empty(writes.Value);
    }

    // --- [COLLECTIONS]

    [Fact]
    public void AnAddCommandCannotRunForOnlyTheFirstOfTwoSelectedCollections() {
        Catalogued empty = new([]);
        Catalogued full = new([new Tagged("First", "a")]);
        Atom<Seq<Catalogued>> added = Atom(Seq<Catalogued>());
        Items<Catalogued, Tagged> items = new(Property.Of(static (Catalogued state) => state.Rows)) {
            Added = Some<Command<Catalogued>>(new Operation<Catalogued>(state => state.Rows.IsEmpty ? Fin.Succ(Observe(added)(state)) : s_refusal)),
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
        Part.Choose choose = Assert.Single(drawn.Choose(static view => view.Behavior.Part).OfType<Part.Choose>());
        drawn.Filter(static view => view.Style.Role == Some(StyleRole.Dismiss))
            .Iter(view => Assert.IsType<Part.Press>(Assert.Single(view.Behavior.Part.ToSeq())).Run(SKRect.Empty).Run());
        Key later = new Key.Named("c");
        Assert.Equal<Seq<Key>>(removable ? [[keys[0], later]] : [], edits.Value.Map(edit => edit.Change(keys.Add(later)).ThrowIfFail()));
        Assert.Equal((ordered, removable), (choose.Ordered, choose.Removable));
        Assert.True(choose.Order.Exists(static order => order.Settable));
    }

    [Fact]
    public void DismissingTheSecondEqualTokenKeepsTheFirstAndAnyLaterAdditions() {
        Atom<Seq<Edit<Seq<string>>>> edits = Atom(Seq<Edit<Seq<string>>>());
        Seq<string> names = ["oak", "ash", "oak"];
        TokenField<string> tokens = new(new Bound<Seq<string>>(RasterFixture.Pane, "Trees", Some(names), Observe(edits)) { Settable = true });
        View dismiss = Flattened(tokens, ui.Context).Filter(static view => view.Style.Role == Some(StyleRole.Dismiss))[2];

        _ = Assert.IsType<Part.Press>(Assert.Single(dismiss.Behavior.Part.ToSeq())).Run(SKRect.Empty).Run();

        Assert.Equal(["oak", "ash", "elm"], Assert.Single(edits.Value).Change(names.Add("elm")).ThrowIfFail(), StringComparer.Ordinal);
    }

    [Fact]
    public void ASearchTermFindsTheCardWithoutBecomingItsCaption() {
        Tagged wanted = new("Veil", "a");
        Tagged other = new("Glow", "b");
        CollectionView<Tagged> gallery = new(new Bound<Seq<Tagged>>(s_current, "Tiles", Some(Seq(wanted, other)), static _ => unitIO),
            item => new Item<Tagged>(item.Name) { Terms = item == wanted ? ["haze", "mist"] : ["light"] },
            static item => new Key.Named(item.Code)) {
            Find = Search.Of("MIST"),
            Arrangement = new Arrangement.Gallery(),
        };
        Seq<AccessibilityNode> nodes = ui.Open(gallery, new SKSize(480f, 320f)).Spoken[RasterFixture.Pane].Flattened;

        Assert.Equal(Some(wanted.Name), Assert.Single(nodes, node => Shows(node, new Key.Named(wanted.Code))).Spoken.Label);
        Assert.DoesNotContain(nodes, node => Shows(node, new Key.Named(other.Code)));
    }

    [Fact]
    public void ListRowsShareTheRoomOfTheListUpToTheirLimitAndNeverBelowTheirContent() {
        Arrangement.List rows = new() {
            Height = new Sizing.Fixed(new Metric.Points(200f)),
            RowHeight = Sizing.Fill with { Limits = new Limits(None, Some<Metric>(new Metric.Points(64f))) },
        };
        Seq<Key> Keys(int count) => [.. Enumerable.Range(1, count).Select(static index => new Key.Ordinal((uint)index))];
        CollectionView<Key> List(Seq<Key> keys, Arrangement.List arrangement)
            => new(new Bound<Seq<Key>>(new Key.Named("rows"), "Rows", Some(keys), static _ => unitIO), static key => new Item<Key>(key.Identifier), identity) {
                Arrangement = arrangement,
            };
        Seq<SKRect> Heights(Seq<Key> keys, Arrangement.List arrangement) {
            Mount shown = ui.Open(List(keys, arrangement), new SKSize(280f, 480f));
            return keys.Map(key => Assert.Single(shown.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, key)).Frame)
                .Add(Assert.Single(shown.Spoken[RasterFixture.Pane].Flattened, static node => node.Role == AccessRole.List).Frame).Strict();
        }

        Seq<SKRect> few = Heights(Keys(2), rows);
        Seq<SKRect> shared = Heights(Keys(5), rows);
        Seq<SKRect> many = Heights(Keys(20), rows);
        float natural = Heights(Keys(1), rows with { RowHeight = Sizing.Content })[0].Height;

        SKRect viewport = shared[5];

        Assert.All(few.Take(2), static row => Assert.Equal(64f, row.Height, 0.5f));
        Assert.All(shared.Take(5), row => Assert.Equal(shared[0].Height, row.Height, 0.5f));
        Assert.InRange(shared[0].Height, natural + 1f, 63f);
        Assert.InRange(viewport.Bottom - shared[4].Bottom, -0.5f, shared[0].Top - viewport.Top + 0.5f);
        Assert.All(many.Take(20), row => Assert.Equal(natural, row.Height, 0.5f));
    }

    [Fact]
    public void ACompactListScrollsTheWholeNewlyChosenRowInsideTheViewport() {
        Seq<Key> keys = [.. Enumerable.Range(1, 32).Select(static index => new Key.Ordinal((uint)index))];
        Bound<Selection> selection = new(s_current, "Selected", Some<Selection>(new Selection.One(Some(keys[0]))), static _ => unitIO) { Settable = true };
        Arrangement.List rows = new() { Height = new Sizing.Fixed(new Metric.Points(72f)), ScrollChosenIntoView = true };
        CollectionView<Key> list = new(new Bound<Seq<Key>>(new Key.Named(nameof(keys)), "Rows", Some(keys), static _ => unitIO),
            static key => new Item<Key>(key.Identifier), identity) { Arrangement = rows, Chosen = Some(selection) };
        SKSize size = new(280f, 480f);
        Mount ordinary = ui.Open(list, size);
        float natural = Assert.Single(ordinary.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, keys[0])).Frame.Height;
        CollectionView<Key> compact = list with { Arrangement = rows with { Compact = true } };
        Mount initial = ui.Open(compact, size);
        CollectionView<Key> moved = compact with { Chosen = Some(selection with { Value = Some<Selection>(new Selection.One(Some(keys[27]))) }) };
        Mount settled = Show(initial, moved, NodaTime.Duration.FromMilliseconds(10)).Advance(NodaTime.Duration.FromSeconds(1)).Next;
        SKRect row = Assert.Single(settled.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, keys[27])).Frame;
        SKRect viewport = Assert.Single(settled.Spoken[RasterFixture.Pane].Flattened, static node => node.Role == AccessRole.List).VisibleFrame.IfNone(SKRect.Empty);

        Assert.Equal(72f, viewport.Height, 0.5f);
        Assert.True(row.Height > 0f && row.Height < natural);
        Assert.Equal(Assert.Single(initial.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, keys[0])).Frame.Height, row.Height, 0.5f);
        Assert.InRange(row.Top, viewport.Top, viewport.Bottom);
        Assert.InRange(row.Bottom, row.Top, viewport.Bottom);
    }

    [Fact]
    public void OpenSheetBodiesFollowTheirOwnersEvenWhenTheyWereChosenInReverse() {
        Seq<Tagged> rows = [new("First", "north"), new("Middle", "east"), new("Last", "south")];
        Selection.Many selection = new([new Key.Named(rows[2].Code), new Key.Named(rows[0].Code)]);
        Group<Tagged> detail = new(new Display<Tagged>(static (item, _) => Some<View>(new View.Text(item.Code))));
        CollectionView<Tagged> sheets = new(new Bound<Seq<Tagged>>(s_current, "Sheets", Some(rows), static _ => unitIO),
            item => new Item<Tagged>(item.Name) { Body = [detail] }, static item => new Key.Named(item.Code)) {
            Arrangement = new Arrangement.Sheets(SKMatrix.Identity, new Metric.Points(120f), Factor.Unit, Limits.Open),
            Layout = Some(new SessionLayout(RasterFixture.Pane)),
            Chosen = Some(new Bound<Selection>(new Key.Named(nameof(selection)), "Open", Some<Selection>(selection), static _ => unitIO) { Settable = true }),
        };
        Seq<AccessibilityNode> nodes = ui.Open(sheets, new SKSize(440f, 860f)).Spoken[RasterFixture.Pane].Flattened;
        SKRect first = Assert.Single(nodes, node => Shows(node, new Key.Named(rows[0].Code))).Frame;
        SKRect middle = Assert.Single(nodes, node => Shows(node, new Key.Named(rows[1].Code))).Frame;
        SKRect last = Assert.Single(nodes, node => Shows(node, new Key.Named(rows[2].Code))).Frame;
        SKRect north = Assert.Single(nodes, node => node.Spoken.Label == Some(rows[0].Code)).Frame;
        SKRect south = Assert.Single(nodes, node => node.Spoken.Label == Some(rows[2].Code)).Frame;

        Assert.True(first.Top < north.Top && north.Bottom <= middle.Top);
        Assert.True(last.Top < south.Top);
        Assert.DoesNotContain(nodes, node => node.Spoken.Label == Some(rows[1].Code));
    }

    [Theory]
    [InlineData(0d, "clear, sky.")]
    [InlineData(1d, "clear, bright, sky.")]
    public void AReorderedSentenceKeepsSeparatorsOnlyBetweenVisibleClauses(double exposure, string expected) {
        Group<Exposed> phrase = new(
            new Display<Exposed>(static (item, _) => Some<View>(new View.Text(item.Note))) { Name = nameof(Exposed.Note) },
            new Display<Exposed>(static (_, _) => Some<View>(new View.Text("bright"))) { Name = nameof(Exposed.Exposure), Shown = static item => item.Exposure is not 0d },
            new Display<Exposed>(static (item, _) => Some<View>(new View.Text(item.Opacity))) { Name = nameof(Exposed.Opacity) }) {
            Template = Some($"{{{nameof(Exposed.Opacity)}}}, {{{nameof(Exposed.Exposure)}}}, {{{nameof(Exposed.Note)}}}."),
            Arrangement = Some<Arrangement>(new Arrangement.Sentence { Separator = ", ", End = "." }),
        };
        Form<Exposed> form = new(new Snapshot<Exposed>([new Exposed(exposure, "sky", "clear")], static (_, _) => unitIO), phrase) { Layout = new SessionLayout(RasterFixture.Pane) };

        Assert.Equal(expected, string.Concat(Texts(Flattened(form, ui.Context))));
    }

    public static TheoryData<View> ZeroWidthCards
        => [
            new Board<Key>([new Key.Ordinal(0), new Key.Ordinal(1)], static key => new Item<Key>(key.Identifier), identity, new Metric.Points(0f)),
            new CollectionView<Key>(new Bound<Seq<Key>>(RasterFixture.Pane, "Tiles", Some<Seq<Key>>([new Key.Ordinal(0), new Key.Ordinal(1)]), static _ => unitIO),
                static key => new Item<Key>(key.Identifier), identity) { Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new Metric.Points(0f)) } },
        ];

    [Theory]
    [MemberData(nameof(ZeroWidthCards), DisableDiscoveryEnumeration = true)]
    public void AZeroTileWidthKeepsCardsInOneColumn(View cards) {
        Seq<View.Grid> grids = toSeq(Flattened(cards, ui.Context).OfType<View.Grid>()).Strict();
        Assert.All(grids, static grid => Assert.Single(grid.Columns.Sizes));
        Assert.Equal<Key>([new Key.Ordinal(0), new Key.Ordinal(1)], grids.Bind(static grid => grid.Rows.Flatten()).Choose(static view => view.Key));
    }

    [Fact]
    public void ZeroHeightFramesFallBackToSquareCards() {
        Key card = new Key.Ordinal(0u);
        CollectionView<Key> film = new(new Bound<Seq<Key>>(RasterFixture.Pane, "Frames", Some(Seq(card)), static _ => unitIO),
            static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = new Arrangement.Frames { Height = new Sizing.Fixed(new Metric.Points(0f)), Rest = new Sizing.Fixed(new Metric.Points(80f)) },
        };

        SKRect frame = Assert.Single(ui.Open(film, new SKSize(240f, 160f)).Spoken[RasterFixture.Pane].Flattened, node => Shows(node, card)).Frame;
        Assert.True(frame.Width > 0f);
        Assert.Equal(frame.Width, frame.Height, 0.5f);
    }

    [Fact]
    public void OnlyTheOddSectionSpansItsLeadingTileAcrossBothColumns() {
        Seq<Key> keys = [new Key.Named("a"), new Key.Named("b"), new Key.Named("c"), new Key.Named("d"), new Key.Named("e")];
        CollectionView<Key> gallery = new(new Bound<Seq<Key>>(new Key.Named("tiles"), "Tiles", Some(keys), static _ => unitIO),
            key => new Item<Key>(key.Identifier) { Section = keys.Take(3).Exists(taken => taken == key) ? "Paper" : "Glass" }, identity) {
            Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new Metric.Points(96f)) },
        };
        Mount mount = ui.Open(gallery, new SKSize(250f, 640f));
        Seq<SKRect> tiles = keys.Map(key => Assert.Single(mount.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, key)).Frame).Strict();

        Assert.Equal(tiles[1].Left, tiles[0].Left, 0.5f);
        Assert.Equal(tiles[2].Right, tiles[0].Right, 0.5f);
        Assert.True(tiles[0].Bottom <= tiles[1].Top);
        Assert.Equal(tiles[1].Top, tiles[2].Top, 0.5f);
        Assert.True(tiles[3].Right <= tiles[4].Left);
        Assert.Equal(tiles[3].Top, tiles[4].Top, 0.5f);
    }

    [Fact]
    public void ChoosingAFrameWritesTheTouchedOrderBackToTheCollection() {
        Context context = ui.Context;
        Catalogued start = new([new Tagged("A", "a"), new Tagged("B", "b"), new Tagged("C", "c")]) { Chosen = [new Key.Named("c")] };
        Atom<Seq<Edit<Catalogued>>> changes = Atom(Seq<Edit<Catalogued>>());
        Items<Catalogued, Tagged> frames = new(Property.Of(static (Catalogued state) => state.Rows)) {
            Selected = Some<Field<Catalogued>>(new Field<Catalogued, Seq<Key>>(Property.Of(static (Catalogued state) => state.Chosen))),
            Arrangement = new Arrangement.Frames(),
        };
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
        Items<Catalogued, Tagged> items = new(Property.Of(static (Catalogued row) => row.Rows)) {
            Arrangement = Some<Arrangement>(new Arrangement.Frames { Height = new Sizing.Fixed(new Metric.Points(60f)) }),
            Weight = Some<Func<Catalogued, Tagged, float>>(static (row, item) => item == row.Rows[0] ? 1f : item == row.Rows[1] ? -2f : 3f),
        };
        Form<Catalogued> form = new(new Snapshot<Catalogued>([state], static (_, _) => unitIO), new Group<Catalogued>(items)) {
            Layout = new SessionLayout(RasterFixture.Pane),
        };
        Seq<AccessibilityNode> nodes = ui.Open(form, new SKSize(520f, 240f)).Spoken[RasterFixture.Pane].Flattened;
        SKRect first = Assert.Single(nodes, node => Shows(node, new Key.Named(state.Rows[0].Code))).Frame;
        SKRect last = Assert.Single(nodes, node => Shows(node, new Key.Named(state.Rows[2].Code))).Frame;

        Assert.True(first.Width > 0f && first.Right <= last.Left);
        Assert.Equal(first.Width * 3f, last.Width, 1f);
        Assert.DoesNotContain(nodes, node => Shows(node, new Key.Named(state.Rows[1].Code)) && node.Frame.Width > 0f);
    }

    [Fact]
    public void AMenuRequestAfterCancellingAPressTargetsOnlyTheFrameUnderThePointer() {
        Seq<Tagged> rows = [new("First", "north"), new("Second", "south")];
        Atom<Seq<Tagged>> activated = Atom(Seq<Tagged>());
        CollectionView<Tagged> frames = new(new Bound<Seq<Tagged>>(s_current, "Frames", Some(rows), static _ => unitIO),
            item => new Item<Tagged>(item.Name) { Actions = [Row.Run<Tagged>(item.Code, _ => Observe(activated)(item))] },
            static item => new Key.Named(item.Code)) {
            Arrangement = new Arrangement.Frames { Rest = new Sizing.Fixed(new Metric.Points(80f)) },
        };
        Mount start = ui.Open(frames, new SKSize(440f, 280f));
        SKRect frame = Assert.Single(start.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, new Key.Named(rows[1].Code))).Frame;
        SKPoint at = new(frame.MidX, frame.MidY);
        Mount cancelled = Dispatch(start, (Pointer(EditPhase.Begin, at), 1, None), (Pointer(EditPhase.Cancel, at), 2, None));
        Mount opened = Dispatch(cancelled, (new InputEvent.Perform(Act.ShowMenu, new Target.At(at)), 3, None));
        Assert.Empty(activated.Value);
        MountedPane menu = Assert.Single(opened.Panes, static pane => !pane.Pane.Equals(RasterFixture.Pane));
        Seq<AccessibilityNode> commands = opened.Spoken[menu.Pane].Flattened;
        Assert.DoesNotContain(commands, node => node.Spoken.Label == Some(rows[0].Code));
        AccessibilityNode command = Assert.Single(commands, node => node.Spoken.Label == Some(rows[1].Code));
        Dispatch invoked = opened.Receive(menu.Pane, new InputEvent.Perform(Act.Press, new Target.Element(command.Key)), NodaTime.Duration.FromMilliseconds(4)).Dispatch;
        invoked.Effects.Iter(static effect => effect.Run());
        Assert.Equal(rows[1], Assert.Single(activated.Value));
    }

    [Fact]
    public void HoveringASiblingWidensItAndKeepsTheChosenFrameWidth() {
        Seq<Key> keys = [new Key.Ordinal(0u), new Key.Ordinal(1u), new Key.Ordinal(2u)];
        CollectionView<Key> strip = new(new Bound<Seq<Key>>(new Key.Named("strip"), "Frames", Some(keys), static _ => unitIO),
            static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = new Arrangement.Frames {
                Rest = new Sizing.Fixed(new Metric.Points(60f)),
                Chosen = Some<Metric>(new Metric.Points(144f)),
                Hovered = Some<Metric>(new Metric.Points(32f)),
            },
            Chosen = Some(new Bound<Selection>(s_current, "Selected", Some<Selection>(new Selection.One(Some(keys[1]))), static _ => unitIO) { Settable = true }),
        };
        Mount start = ui.Open(strip, new SKSize(440f, 160f));
        SKRect Frame(Mount mount, int index) => Assert.Single(mount.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, keys[index])).Frame;
        SKRect first = Frame(start, 0);
        Mount over = start.Receive(RasterFixture.Pane, new InputEvent.Hover(Some(new SKPoint(first.MidX, first.MidY))), NodaTime.Duration.FromMilliseconds(10)).Next;
        Mount settled = over.Advance(NodaTime.Duration.FromSeconds(1)).Next;

        Assert.Equal(first.Width + 32f, Frame(settled, 0).Width, 0.5f);
        Assert.Equal(Frame(start, 1).Width, Frame(settled, 1).Width, 0.5f);
        Assert.Equal(Frame(start, 2).Left + 32f, Frame(settled, 2).Left, 0.5f);
        Mount left = settled.Receive(RasterFixture.Pane, new InputEvent.Hover(None), NodaTime.Duration.FromMilliseconds(1010)).Next;
        Mount restored = left.Advance(NodaTime.Duration.FromSeconds(2)).Next;
        Assert.Equal(first, Frame(restored, 0));
        Assert.Equal(Frame(start, 1), Frame(restored, 1));
    }

    [Fact]
    public void VerticalWheelMotionMovesAnOverflowingFilmStripByThePreciseDeviceDistance() {
        Seq<Key> keys = [.. Enumerable.Range(0, 8).Select(static index => new Key.Ordinal((uint)index))];
        Metric rest = new Metric.Points(80f);
        CollectionView<Key> strip = new(new Bound<Seq<Key>>(new Key.Named("strip"), "Frames", Some(keys), static _ => unitIO),
            static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = new Arrangement.Frames { Rest = new Sizing.Fixed(rest) { Limits = new Limits(Some(rest), None) } },
        };
        Mount start = ui.Open(strip, new SKSize(280f, 120f));
        SKRect frame = Assert.Single(start.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, keys[1])).Frame;
        InputEvent.Scroll wheel = new(EditPhase.Step, new SKPoint(frame.MidX, frame.MidY), new Vector2(0f, -29f)) { Precise = true };
        Mount moved = start.Receive(RasterFixture.Pane, wheel, NodaTime.Duration.FromMilliseconds(10)).Next;
        SKRect scrolled = Assert.Single(moved.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, keys[1])).Frame;

        Assert.Equal(frame.Left - 29f, scrolled.Left, 0.5f);
        Assert.Equal(frame.Top, scrolled.Top);
    }

    [Fact]
    public void AThumbnailListMarksEachRowByItsOwnOutcomeAndByTheHoverOfAnotherView() {
        Key failed = new Key.Named("failed");
        Key omitted = new Key.Named("omitted");
        Key linked = new Key.Named("linked");
        CollectionView<Key> list = new(new Bound<Seq<Key>>(s_current, "Prints", Some(Seq(failed, omitted, linked)), static _ => unitIO), key => new Item<Key>(key.Identifier) {
            Picture = Some<ItemPicture>(new ItemPicture.Drawn(new View.Layers())),
            Progress = key == failed ? Some<Progress>(new Progress.Failed(Fault.Of(SkiaReason.Missing, key))) : None,
            Omitted = key == omitted,
        }, static key => key) {
            Arrangement = new Arrangement.List { Thumbnail = Some(new BoxSizing(new Sizing.Fixed(new Metric.Points(60f)), new Sizing.Fixed(new Metric.Points(40f)))) },
            Hover = Some(linked),
        };
        Seq<View> drawn = Flattened(list.Drawn(ui.Context), ui.Context);

        Assert.Equal(toHashSet(Seq(StyleState.Refused)), Assert.Single(drawn, view => view.Key == Some(failed)).Style.States);
        Assert.Equal(toHashSet(Seq(StyleState.Muted)), Assert.Single(drawn, view => view.Key == Some(omitted)).Style.States);
        Assert.Equal(toHashSet(Seq(StyleState.Highlighted)), Assert.Single(drawn, view => view.Key == Some(linked)).Style.States);
    }

    [Fact]
    public void ASeparatedListRulesBetweenItsRowsAndNotAboveOrBelowThem() {
        Seq<Key> keys = [new Key.Named("pool"), new Key.Named("gate"), new Key.Named("court")];
        CollectionView<Key> list = new(new Bound<Seq<Key>>(s_current, "Views", Some(keys), static _ => unitIO), static key => new Item<Key>(key.Identifier), static key => key) {
            Arrangement = new Arrangement.List { Separators = true },
        };

        Assert.Equal(2, Flattened(list.Drawn(ui.Context), ui.Context).Count(static view => view.Style.Role == Some(StyleRole.Divider)));
        Assert.Equal(0, Flattened((list with { Arrangement = new Arrangement.List() }).Drawn(ui.Context), ui.Context)
            .Count(static view => view.Style.Role == Some(StyleRole.Divider)));
    }

    [Fact]
    public void AThumbnailRowDrawsItsShareAlongThePictureAndOffersOnlyItsPrimaryActionInline() {
        Item<Key> face = new("Garden side") {
            Picture = Some<ItemPicture>(new ItemPicture.Drawn(new View.Layers())),
            Reading = Some("Due 03:11"),
            Progress = Some<Progress>(new Progress.Running(Some((Done: 3L, Total: 4L)))),
            Actions = [Row.Run<Key>("Retry last", static _ => unitIO) with { Emphasis = Emphasis.Primary }, Row.Run<Key>("Rename", static _ => unitIO)],
        };
        CollectionView<Key> list = new(new Bound<Seq<Key>>(s_current, "Night", Some(Seq(s_current)), static _ => unitIO), _ => face, static key => key) {
            Arrangement = new Arrangement.List { Thumbnail = Some(new BoxSizing(new Sizing.Fixed(new Metric.Points(70f)), new Sizing.Fixed(new Metric.Points(48f)))) },
        };
        Seq<View> drawn = Flattened(list.Drawn(ui.Context), ui.Context);
        View well = Assert.Single(drawn, static view => view.Style.Role == Some(StyleRole.Well));
        Figure.Region share = Assert.Single(Flattened(well, ui.Context).OfType<View.Mark>().Select(static mark => mark.Figure).OfType<Figure.Region>());

        Assert.Equal(Some((0f, 0.75f)), share.First.Map(static span => (span.From, span.To)));
        Assert.Empty(drawn.OfType<ProgressIndicator>());
        Assert.Contains("Due 03:11", Texts(drawn), StringComparer.Ordinal);
        Assert.Contains("Retry last", Texts(drawn), StringComparer.Ordinal);
        Assert.DoesNotContain("Rename", Texts(drawn), StringComparer.Ordinal);
    }

    // --- [TRANSFERS]

    public static TheoryData<Transfer, SkiaReason> InvalidFileDrops
        => new() {
            { new Transfer.Files([]), SkiaReason.Missing },
            { new Transfer.Keys([[new Key.Ordinal(0u)]]), SkiaReason.Unfit },
        };

    [Theory]
    [MemberData(nameof(InvalidFileDrops), DisableDiscoveryEnumeration = true)]
    public void AFileFieldDistinguishesAnEmptyFileDropFromAnUnsupportedPayload(Transfer transfer, SkiaReason reason) {
        Atom<Seq<Edit<FileInfo>>> edits = Atom(Seq<Edit<FileInfo>>());
        FileField<FileInfo> field = new(new Bound<FileInfo>(new Key.Ordinal(0u), nameof(field), None, Observe(edits)) { Settable = true });
        Drop drop = Assert.Single(field.Drawn(ui.Context).Behavior.Drop.ToSeq());

        Expect.FailedReason(drop.Accepted(transfer, None, Placement.Inside), reason);
        Assert.Empty(edits.Value);
    }

    [Fact]
    public void RenamingAFileByItsShownNameKeepsItInItsFolder() {
        string folder = Path.Combine(Path.GetTempPath(), nameof(RenamingAFileByItsShownNameKeepsItInItsFolder));
        FileInfo original = new(Path.Combine(folder, "a.txt"));
        Atom<Seq<Edit<FileInfo>>> edits = Atom(Seq<Edit<FileInfo>>());
        FileField<FileInfo> field = new(new Bound<FileInfo>(new Key.Ordinal(0u), nameof(field), Some(original), Observe(edits)) { Settable = true });
        TextField entry = Assert.Single(Flattened(field, ui.Context).OfType<TextField>());

        _ = entry.Value.Write(EditPhase.Commit, "b.txt").Run();

        Assert.Equal(Path.Combine(folder, "b.txt"), Assert.Single(edits.Value).Change(original).ThrowIfFail().FullName);
    }

    // --- [VARIATION]

    [Theory]
    [InlineData(-3d, 6d, -0.5f)]
    [InlineData(-5d, 2d, -1f)]
    [InlineData(-1d, 0d, 0f)]
    public void AVariedFieldWritesTheSignedRatioAndKeepsTheSourceWhenTheUpperHandleReachesZero(double low, double high, float share) {
        Context context = ui.Context;
        Weighted sample = new(new Strength(4d, -0.25f, Some<Key>(new Key.Named("sky"))));
        Atom<Seq<Edit<Weighted>>> edits = Atom(Seq<Edit<Weighted>>());
        Property<Weighted, Strength> amount = Property.Of(static (Weighted model) => model.Amount);
        Form<Weighted> form = new(new Snapshot<Weighted>([sample], (_, edit) => Observe(edits)(edit)), new Group<Weighted>(new Field<Weighted, Strength>(amount))) {
            Layout = new SessionLayout(RasterFixture.Pane),
        };
        Slider<(double Low, double High)> control = Assert.Single(Flattened(form.Drawn(context), context)
            .OfType<Slider<(double Low, double High)>>().DistinctBy(static bar => bar.Value.Key));

        control.Value.Write(EditPhase.Commit, (low, high)).Run();
        Weighted changed = Assert.Single(edits.Value).Change(sample).ThrowIfFail();
        Assert.Equal(new Strength(high, share, sample.Amount.Follows), changed.Amount);
    }

    [Fact]
    public void TheHandlesForNegativeVariationAppearInIncreasingOrder() {
        Weighted model = new(new Strength(-8d, 0.25f, Some<Key>(new Key.Ordinal(0u))));
        Property<Weighted, Strength> amount = Property.Of(static (Weighted value) => value.Amount);
        Form<Weighted> form = new(new Snapshot<Weighted>([model], static (_, _) => unitIO),
            new Group<Weighted>(new Field<Weighted, Strength>(amount))) { Layout = new SessionLayout(RasterFixture.Pane) };

        Slider<(double Low, double High)> bar = Assert.Single(Flattened(form, ui.Context)
            .OfType<Slider<(double Low, double High)>>().DistinctBy(static control => control.Value.Key));

        Assert.Equal(Some((-8d, -2d)), bar.Value.Value);
    }
}
