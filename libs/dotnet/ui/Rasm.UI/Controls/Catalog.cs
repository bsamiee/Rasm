using System.Diagnostics.Tracing;
using System.Globalization;
using NodaTime;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Specimen(
    bool Switch, double Amount, (double Low, double High) Span, UnitPoint At, UnitLine Line, UnitRect Region, Gear Gear,
    Option<double> Optional, HashSet<Gear> Gears, Unicolour Color, ColorRamp Ramp, ToneCurve Curve, string Text,
    FileInfo File, LocalDate Date, Shortcut Chord, Seq<string> Items) {
    public static Specimen Default { get; } = new(
        Switch: true,
        Amount: (double)Fraction.Half,
        Span: (0.25d, 0.75d),
        At: UnitPoint.Center,
        Line: new UnitLine(UnitPoint.Start, UnitPoint.Center),
        Region: new UnitRect(UnitPoint.Start, UnitPoint.Center),
        Gear: Gear.Normal,
        Optional: Some((double)Fraction.Half),
        Gears: [Gear.Fine, Gear.Coarse],
        Color: Colourmaps.Viridis.Map((double)Fraction.Half),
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

    public Seq<Tier> Tiers { get; init; } = toSeq(Tier.Items);
    public Seq<StyleState> States { get; init; } = [
        StyleState.Rest, StyleState.Hovered, StyleState.Pressed, StyleState.Dragged, StyleState.Disabled, StyleState.Chosen,
        StyleState.Changed, StyleState.Mixed, StyleState.Busy, StyleState.Refused, StyleState.Focused, StyleState.Inactive,
    ];

    private Bound<Seq<string>> Items => Property.Of<Specimen, Seq<string>>(static specimen => specimen.Items).In(Specimen);

    private static Bound<Selection> Chosen => new(s_catalog, nameof(Catalog), Some(Selection.Unselected), static _ => unitIO) { Settable = true };

    private static Bound<Key> Opened(Seq<string> items) => new(s_catalog, nameof(Catalog), items.Head.Map(static item => (Key)new Key.Named(item)), static _ => unitIO) { Settable = true };

    // --- [DRAWING]

    public override View Drawn(Context context)
        => new View.Scroll(PhysicalAxis.Vertical, new View.Stack(PhysicalAxis.Vertical, Tiers.Map((tier, row) => (View)new View.Stack(PhysicalAxis.Horizontal, States.Map((state, column) => Copy(tier, state, new Key.Path([Grips.Keyed(row), Grips.Keyed(column)])))) {
            Style = new(tier.Role),
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        })) {
            Gap = Gap.Group,
        }).Grown;

    private View Copy(Tier tier, StyleState state, Key key)
        => new View.Stack(PhysicalAxis.Vertical, Seq<View>(new Form<Specimen>(Specimen, Group<Specimen>.Derived) { Layout = new SessionLayout(s_catalog) }) + Controls(Items.Value.IfNone([]))) {
            Key = key,
            Style = new(tier.Role) { States = [state] },
        };

    private Seq<View> Controls(Seq<string> items)
        => [
            new Elements<string>(Items, static item => new Item<string>(item) { Note = item }, static item => new Key.Named(item)) { Chosen = Chosen },
            new Elements<string>(Items, static item => new Item<string>(item), static item => new Key.Named(item)) { Arrangement = new Arrangement.Gallery(), Chosen = Chosen, Numbered = true },
            new Elements<string>(Items, static item => new Item<string>(item), static item => new Key.Named(item)) { Arrangement = new Arrangement.Frames(), Chosen = Chosen },
            new Table<string>(new Content<Seq<string>>.Ready(items), static item => new Key.Named(item), [new Column<string>(s_catalog, nameof(Catalog)) { Text = Some<Func<string, string>>(static item => item) }]) { Chosen = Chosen, Numbered = true },
            new Tabs(items.Map(static item => (Key)new Key.Named(item)), static key => new Item<Key>(key.Identifier), Opened(items)),
            new Breadcrumbs(items.Map(static item => (Key)new Key.Named(item)), static key => new Item<Key>(key.Identifier), static _ => unitIO),
            new Board<string>(items, static item => new Item<string>(item) { Note = item }, static item => new Key.Named(item), Gap.Margin) { Chosen = Chosen },
            new Strip<Specimen>(Group<Specimen>.Derived.Bind(static group => group.Rows), Specimen) { Axis = PhysicalAxis.Horizontal },
            new Menu<Specimen>(Group<Specimen>.Derived.Bind(static group => group.Rows), Specimen),
            new CodeView(items) { Chosen = Chosen },
            new DocumentView(string.Join('\n', items.Map(static item => $"- {item}"))),
            new Log(items.Map((item, index) => new LogEntry(new Key.Named(item), NodaConstants.UnixEpoch, Enum.GetValues<EventLevel>()[index % Enum.GetValues<EventLevel>().Length], item))) { Chosen = Chosen },
            new View.Stack(PhysicalAxis.Horizontal, Seq<Progress>(new Progress.Waiting(), new Progress.Running(None), new Progress.Done(), new Progress.Failed(Fault.Of(UIReason.Refused, nameof(Catalog))))
                .Bind(static progress => toSeq(ProgressStyle.Items).Map(style => (View)new ProgressIndicator(progress) { Form = style }))),
            new Content<string>.Empty(nameof(Catalog)).Drawn(static item => new View.Text(item)),
        ];
}
