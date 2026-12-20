using System.Diagnostics.Tracing;
using System.Globalization;
using System.Numerics;
using NodaTime;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Controls.Sequences;
using Rasm.Skia.Controls.SourceCode;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Graph;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Skia.Controls;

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
    private static readonly Func<string, View> s_text = static item => new Text(item);
    private static readonly Func<string, Item<string>> s_face = static item => new Item<string>(item) { Note = item };
    private static readonly Func<Key, Item<Key>> s_tab = static key => new Item<Key>(key.Identifier);
    private static readonly Func<Key, IO<Unit>> s_refused = static key => IO.fail<Unit>(Fault.Of(SkiaReason.Derived, key));
    private static readonly Func<(string Name, Cue Cue), Key> s_cued = static held => new Key.Named(held.Name);
    private static readonly Lens<(string Name, Cue Cue), Cue> s_cue = Lens<(string Name, Cue Cue), Cue>.New(static held => held.Cue, static cue => held => held with { Cue = cue });
    private static readonly Interface<Specimen> s_interface = new(new Tool<Specimen>(nameof(Specimen)));
    private static readonly Waits s_waits = new();

    public Seq<Tier> Tiers { get; init; } = toSeq(Tier.Items);
    public Seq<StyleState> States { get; init; } = toSeq(StyleState.Items);

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Seq<Group<Specimen>> groups = Group.Derived<Specimen>();
        Form<Specimen> form = new(Specimen, groups) { Layout = new SessionLayout(s_catalog) };
        Seq<View> controls = form.Cons(Controls(Property.Of<Specimen, Seq<string>>(static specimen => specimen.Items).In(Specimen),
            groups.Bind(static group => group.Rows), form.Layout));
        return new Scroll(PhysicalAxis.Vertical, new Flex(PhysicalAxis.Vertical, Tiers.Map((tier, row) => (View)new Flex(PhysicalAxis.Horizontal,
            States.Map((state, column) => (View)new Flex(PhysicalAxis.Vertical, controls) {
                Key = new Key.Path([Grips.Keyed(row), Grips.Keyed(column)]),
                Style = new(tier.Role) { States = [state] },
            })) {
            Style = new(tier.Role),
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        })) {
            Gap = Gap.Group,
        }).Grown();
    }

    private Seq<View> Controls(Bound<Seq<string>> bound, Seq<Row<Specimen>> rows, SessionLayout layout) {
        Seq<string> items = bound.Value.IfNone([]);
        Seq<Key> keys = items.Map(s_named);
        Bound<Selection> chosen = Shown<Selection>(nameof(Selection), new Selection.One(keys.Head));
        Bound<Key> opened = Shown(nameof(Tabs), keys.Head);
        Part.Navigate navigation = new(Shown<PlotPlane>(nameof(Part.Navigate), PlotPlane.Cartesian.Unit));
        CollectionView<string> collection = new(bound, s_face, s_named) { Chosen = chosen, Numbered = true };
        Content<Seq<string>> ready = new Content<Seq<string>>.Ready(items);
        Seq<Arrangement> arrangements = [collection.Arrangement, new Arrangement.Outline(), new Arrangement.Gallery(), new Arrangement.Icons(),
            new Arrangement.Sheets(SKMatrix.Identity, new Metric.Controls(1f), Factor.Unit, Limits.Open) { Callout = Side.Far },
            new Arrangement.Line(), new Arrangement.Table(), new Arrangement.Tabs()];
        Seq<FrameComposition> compositions = [collection.Composition, new FrameComposition.Slices(),
            new FrameComposition.Wipe(Shown<Fraction>(nameof(FrameComposition.Wipe), Fraction.Half)), new FrameComposition.Difference()];
        return arrangements.Map<View>(arrangement => collection with { Arrangement = arrangement })
            + compositions.Map<View>(composition => collection with { Arrangement = new Arrangement.Frames(), Composition = composition })
            + [
                new Disclosure(nameof(Disclosure), Shown<bool>(nameof(Disclosure), value: true), new Text(nameof(Disclosure))),
                new Accordion(items.Take(3).Map(static item => new AccordionSection(s_named(item), item, s_text(item))),
                    Shown<HashSet<Key>>(nameof(Accordion), toHashSet(keys.Take(1)))) { Exclusive = true },
                new PickerField<string>(Shown(nameof(PickerField<>), Some(items.Head)), _ => IO.pure(items.Head)) {
                    EmptyText = nameof(PickerField<>),
                },
                new SegmentTrack(items.Take(4).Map(static (item, index) => new TrackSegment(s_named(item), item, index + 1f))) { Label = nameof(SegmentTrack) },
                new Strip<Specimen>(rows, Specimen) { Axis = PhysicalAxis.Horizontal, SynchronizedCollapse = true },
                new Form<Specimen>(Specimen, new Group<Specimen>(Row.Of<Specimen, string>(static value => value.Text), Row.Of<Specimen, double>(static value => value.Amount)) {
                    Arrangement = new Arrangement.Sentence { Separator = Specimen.Format.Culture.TextInfo.ListSeparator + " " },
                }) { Layout = layout },
                new Toggle(Property.Of<Specimen, bool>(static value => value.Switch).In(Specimen)) { Form = ControlForm.Momentary, Content = [new Text(nameof(ControlForm.Momentary))] },
                new Table<string>(ready, s_named, [new Column<string>(s_catalog, nameof(Catalog)) { Text = Some<Func<string, string>>(identity) }]) { Chosen = chosen, Numbered = true },
                new ToolPanel<Specimen>(s_interface, Specimen, Shown<Key>(nameof(ToolPanel<>), new Key.Named(nameof(Specimen)))),
                new Strip<Specimen>(rows, Specimen) { Axis = PhysicalAxis.Horizontal },
                new EdgeHandle(Shown<PanelState>(nameof(EdgeHandle), PanelState.Docked), Side.Near),
                new Notices(keys.Zip(items.Map(static item => new Toast(item))).Map(static held => (held.First, held.Second, held.Second.Lifetime(s_waits))), s_refused),
                new Menu<Specimen>(rows, Specimen),
                new Tabs(keys, s_tab, opened),
                new Steps(items.Map(static item => new Step(s_named(item), item, s_text(item))), opened, s_refused(s_catalog)),
                new Breadcrumbs(keys, s_tab, s_refused),
                new Split(PhysicalAxis.Horizontal, items.Map(s_text), Shown<Seq<Factor>>(nameof(Split), items.Map(static _ => Factor.Unit))),
                new Flex(PhysicalAxis.Horizontal, Seq<Content<string>>(
                        new Content<string>.Pending(), new Content<string>.Ready(nameof(Catalog)), new Content<string>.Empty(nameof(Catalog)),
                        new Content<string>.Failed(Fault.Of(SkiaReason.Refused, nameof(Catalog))))
                    .Map(content => content.Drawn(s_text))),
                new Flex(PhysicalAxis.Horizontal, Seq<Progress>(
                        new Progress.Waiting(), new Progress.Running(None), new Progress.Running(Some((Done: 1L, Total: 2L))), new Progress.Done(),
                        new Progress.Failed(Fault.Of(SkiaReason.Refused, nameof(Catalog))))
                    .Bind(static progress => Seq(ControlForm.Meter, ControlForm.Gauge).Map(form => (View)new ProgressIndicator(progress) { Form = form }))),
                new ImageView(new Content<ImageSource>.Pending()) { Caption = nameof(ImageView) },
                new SeriesViewer<string>(navigation, [new Series<string>(s_catalog, nameof(Catalog), ready, s_text)], s_named) { Chosen = chosen },
                new CodeView(items) { Chosen = chosen },
                new Diff(new CodeView(items), new CodeView(items.Rev()), [(System.Range.All, System.Range.All)]),
                new DocumentView(string.Join('\n', items.Map(static item => $"- {item}"))),
                new Log(toSeq(items.Zip(Enum.GetValues<EventLevel>().Repeat(), static (item, level) =>
                    new LogEntry(s_named(item), NodaConstants.UnixEpoch, level, item)))) { Chosen = chosen },
                new NodeGraph(items.Map(static item => new GraphNode(s_named(item), item)), Vector2.One, navigation) { Chosen = chosen },
                new Timeline<(string Name, Cue Cue)>(PlotPlane.Track.Unit(PhysicalAxis.Horizontal),
                    Shown<Seq<Lane<(string Name, Cue Cue)>>>(nameof(Timeline<>), Seq(new Lane<(string Name, Cue Cue)>(s_catalog, nameof(Catalog),
                        items.Map((item, index) => (Name: item, Cue: (Cue)new Cue.Point((float)index / items.Count)))))),
                    s_cued, s_cue) { Chosen = chosen },
                new Board<string>(items, s_face, s_named, Gap.Margin) { Chosen = chosen },
            ];
    }

    private static Bound<T> Shown<T>(string name, Option<T> value) where T : notnull => new(new Key.Named(name).Under(s_catalog), name, value, _ => IO.fail<Unit>(Fault.Of(SkiaReason.Derived, name)));
}
