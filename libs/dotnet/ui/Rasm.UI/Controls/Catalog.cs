using System.Diagnostics.Tracing;
using System.Globalization;
using System.Numerics;
using NodaTime;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Specimen(
    bool Switch, double Amount, (double Low, double High) Span, UnitPoint At, UnitLine Line, UnitRect Region, Gear Gear,
    Option<double> Optional, HashSet<Gear> Gears, Unicolour Color, ColorRamp Ramp, ToneCurve Curve, string Text,
    FileInfo File, LocalDate Date, Shortcut Chord, Seq<string> Items) {
    [MethodShape]
    public static Specimen Default()
        => new(
            Switch: true,
            Amount: Fraction.Half,
            Span: (0.25d, 0.75d),
            At: UnitPoint.Center,
            Line: new UnitLine(UnitPoint.Start, UnitPoint.Center),
            Region: new UnitRect(UnitPoint.Start, UnitPoint.Center),
            Gear: Gear.Normal,
            Optional: Some((double)Fraction.Half),
            Gears: [Gear.Fine, Gear.Coarse],
            Color: Colourmaps.Viridis.Map(Fraction.Half),
            Ramp: new ColorRamp.Mapped(Colourmaps.Viridis),
            Curve: ToneCurve.Identity,
            Text: nameof(Specimen),
            File: new FileInfo(typeof(Specimen).Assembly.Location),
            Date: NodaConstants.UnixEpoch.InUtc().Date,
            Chord: new Shortcut.Pressed(ConsoleKey.K),
            Items: toSeq(CultureInfo.InvariantCulture.DateTimeFormat.DayNames));

    public double Reading => Span.High - Span.Low;
}

public sealed record Catalog(Snapshot<Specimen> Specimen) : View.Component {

    // --- [STATE]

    private static readonly Key s_catalog = new Key.Named(nameof(Catalog));
    private static readonly Func<string, Key> s_named = static item => new Key.Named(item);
    private static readonly Func<string, string> s_written = static item => item;
    private static readonly Func<string, View> s_text = static item => new Text(item);
    private static readonly Func<string, Item<string>> s_face = static item => new Item<string>(item) { Note = item };
    private static readonly Func<Key, Item<Key>> s_tab = static key => new Item<Key>(key.Identifier);
    private static readonly Func<Key, IO<Unit>> s_refused = static key => IO.fail<Unit>(Fault.Of(UIReason.Derived, key));
    private static readonly Func<(string Name, Cue Cue), Key> s_cued = static held => new Key.Named(held.Name);
    private static readonly Lens<(string Name, Cue Cue), Cue> s_cue = Lens<(string Name, Cue Cue), Cue>.New(static held => held.Cue, static cue => held => held with { Cue = cue });
    private static readonly Interface<Specimen> s_interface = new(new Tool<Specimen>(nameof(Specimen)));
    private static readonly Waits s_waits = new();

    public Seq<Tier> Tiers { get; init; } = toSeq(Tier.Items);
    public Seq<StyleState> States { get; init; } = [
        StyleState.Rest, StyleState.Hovered, StyleState.Pressed, StyleState.Dragged, StyleState.Disabled, StyleState.Muted, StyleState.Chosen,
        StyleState.Changed, StyleState.Mixed, StyleState.Busy, StyleState.Refused, StyleState.Focused, StyleState.Inactive,
    ];

    private Bound<Seq<string>> Items => Property.Of<Specimen, Seq<string>>(static specimen => specimen.Items).In(Specimen);

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Seq<View> controls = Controls(Items.Value.IfNone([]));
        return new Scroll(PhysicalAxis.Vertical, new Flex(PhysicalAxis.Vertical, Tiers.Map((tier, row) => (View)new Flex(PhysicalAxis.Horizontal,
            States.Map((state, column) => (View)new Flex(PhysicalAxis.Vertical,
                Seq<View>(new Form<Specimen>(Specimen, Group.Derived<Specimen>()) { Layout = new SessionLayout(s_catalog) }) + controls) {
                Key = new Key.Path([Grips.Keyed(row), Grips.Keyed(column)]),
                Style = new(tier.Role) { States = [state] },
            })) {
            Style = new(tier.Role),
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        })) {
            Gap = Gap.Group,
        }).Grown();
    }

    private Seq<View> Controls(Seq<string> items) {
        Seq<Key> keys = items.Map(s_named);
        Bound<Selection> chosen = Shown<Selection>(nameof(Selection), new Selection.One(keys.Head));
        Bound<Key> opened = Shown(nameof(Tabs), keys.Head);
        Part.Navigate navigation = new(Shown<PlotPlane>(nameof(Part.Navigate), PlotPlane.Cartesian.Unit));
        return toSeq(Seq<Arrangement>(new Arrangement.List(), new Arrangement.Outline(), new Arrangement.Frames(), new Arrangement.Gallery(), new Arrangement.Icons(),
                new Arrangement.Sheets(SKMatrix.Identity, new Metric.Controls(1f), Factor.Unit, Limits.Open) { Callout = Side.Far },
                new Arrangement.Line(), new Arrangement.Table(), new Arrangement.Tabs())
            .Map(arrangement => (View)new CollectionView<string>(Items, s_face, s_named) { Arrangement = arrangement, Chosen = chosen, Numbered = true }))
            + [
                new CollectionView<string>(Items, s_face, s_named) {
                    Arrangement = new Arrangement.Frames(),
                    Composition = new FrameComposition.Slices(),
                    Chosen = chosen,
                    Numbered = true,
                },
                new Disclosure(nameof(Disclosure), Shown(nameof(Disclosure), Some(true)), new Text(nameof(Disclosure))),
                new Accordion(items.Take(3).Map(static item => new AccordionSection(new Key.Named(item), item, new Text(item))),
                    Shown<HashSet<Key>>(nameof(Accordion), Some(keys.Head.Map(static key => toHashSet([key])).IfNone(HashSet<Key>.Empty)))) { Exclusive = true },
                new PickerField<string>(Shown<Option<string>>(nameof(PickerField<>), Some(items.Head)), _ => IO.pure(items.Head)) {
                    EmptyText = nameof(PickerField<>),
                },
                new SegmentTrack(items.Take(4).Map(static (item, index) => new TrackSegment(new Key.Named(item), item, index + 1f))) { Label = nameof(SegmentTrack) },
                new ActionRow<Specimen>(Group.Derived<Specimen>().Bind(static group => group.Rows), Specimen),
                new Form<Specimen>(Specimen, new Group<Specimen>(
                    new Field<Specimen, string>(Property.Of<Specimen, string>(static value => value.Text)),
                    new Field<Specimen, double>(Property.Of<Specimen, double>(static value => value.Amount))) {
                    Arrangement = new Arrangement.Sentence { Separator = Specimen.Format.Culture.TextInfo.ListSeparator + " " },
                }) { Layout = new SessionLayout(s_catalog) },
                new Toggle(Property.Of<Specimen, bool>(static value => value.Switch)
                    .In(Specimen)) { Form = ControlForm.Momentary, Content = [new Text(nameof(ControlForm.Momentary))] },
                new Table<string>(new Content<Seq<string>>.Ready(items), s_named,
                    [new Column<string>(s_catalog, nameof(Catalog)) { Text = s_written }]) { Chosen = chosen, Numbered = true },
                new ToolPanel<Specimen>(s_interface, Specimen, Shown<Key>(nameof(ToolPanel<>), new Key.Named(nameof(Specimen)))),
                new Strip<Specimen>(Group.Derived<Specimen>().Bind(static group => group.Rows), Specimen) { Axis = PhysicalAxis.Horizontal },
                new EdgeHandle(Shown<PanelState>(nameof(EdgeHandle), PanelState.Docked), Side.Near),
                new Notices(keys.Zip(items.Map(static item => new Toast(item))).Map(static held => (held.First, held.Second, held.Second.Lifetime(s_waits))), s_refused),
                new Menu<Specimen>(Group.Derived<Specimen>().Bind(static group => group.Rows), Specimen),
                new Tabs(keys, s_tab, opened),
                new Steps(items.Map(static item => new Step(new Key.Named(item), item, new Text(item))), opened, s_refused(s_catalog)),
                new Breadcrumbs(keys, s_tab, s_refused),
                new Split(PhysicalAxis.Horizontal, items.Map(s_text), Shown<Seq<Factor>>(nameof(Split), items.Map(static _ => Factor.Unit))),
                new Flex(PhysicalAxis.Horizontal, Seq<Content<string>>(
                        new Content<string>.Pending(), new Content<string>.Ready(nameof(Catalog)), new Content<string>.Empty(nameof(Catalog)),
                        new Content<string>.Failed(Fault.Of(UIReason.Refused, nameof(Catalog))))
                    .Map(content => content.Drawn(s_text))),
                new Flex(PhysicalAxis.Horizontal, Seq<Progress>(
                        new Progress.Waiting(), new Progress.Running(None), new Progress.Running(Some((Done: 1L, Total: 2L))), new Progress.Done(),
                        new Progress.Failed(Fault.Of(UIReason.Refused, nameof(Catalog))))
                    .Bind(static progress => Seq(ControlForm.Meter, ControlForm.Gauge).Map(form => (View)new ProgressIndicator(progress) { Form = form }))),
                new ImageView(new Content<ImageSource>.Pending()) { Caption = nameof(ImageView) },
                new SeriesViewer<string>(navigation, [new Series<string>(s_catalog, nameof(Catalog), new Content<Seq<string>>.Ready(items), s_text)], s_named) { Chosen = chosen },
                new CodeView(items) { Chosen = chosen },
                new Diff(new CodeView(items), new CodeView(items.Rev()), [(System.Range.All, System.Range.All)]),
                new DocumentView(string.Join('\n', items.Map(static item => $"- {item}"))),
                new Log(toSeq(items.Zip(Enum.GetValues<EventLevel>().Repeat(), static (item, level) =>
                    new LogEntry(new Key.Named(item), NodaConstants.UnixEpoch, level, item)))) { Chosen = chosen },
                new NodeGraph(items.Map(static item => new GraphNode(new Key.Named(item), item)), Vector2.One, navigation) { Chosen = chosen },
                new Timeline<(string Name, Cue Cue)>(PlotPlane.Track.Unit(PhysicalAxis.Horizontal),
                    Shown<Seq<Lane<(string Name, Cue Cue)>>>(nameof(Timeline<>), Seq(new Lane<(string Name, Cue Cue)>(s_catalog, nameof(Catalog),
                        items.Map((item, index) => (Name: item, Cue: (Cue)new Cue.Point((float)index / items.Count)))))),
                    s_cued, s_cue) { Chosen = chosen },
                new Board<string>(items, s_face, s_named, Gap.Margin) { Chosen = chosen },
            ];
    }

    private static Bound<T> Shown<T>(string name, Option<T> value) where T : notnull => new(new Key.Named(name).Under(s_catalog), name, value, _ => IO.fail<Unit>(Fault.Of(UIReason.Derived, name)));
}
