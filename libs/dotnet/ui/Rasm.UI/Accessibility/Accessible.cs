using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Accessible : Monoid<Accessible> {
    public static Accessible Derived { get; } = new();

    static Accessible Monoid<Accessible>.Empty => Derived;

    [SetsRequiredMembers]
    public Accessible() { }

    private Accessible(Unit _) { }

    public required Option<AccessRole> Role { get; init; }
    public required Option<string> Label { get; init; }
    public required Option<string> Help { get; init; }
    public required Option<Shortcut> Shortcut { get; init; }
    public required Option<AccessValue> Value { get; init; }
    public required Option<bool> Expanded { get; init; }
    public required Option<PhysicalAxis> Orientation { get; init; }
    public required AccessLive Live { get; init; } = AccessLive.Inherited;
    public required Option<ChartDescription> Chart { get; init; }
    public required Option<Key> LabelledBy { get; init; }

    public Accessible Combine(Accessible rhs)
        => new(unit) {
            Role = Role | rhs.Role,
            Label = Label | rhs.Label,
            Help = Help | rhs.Help,
            Shortcut = Shortcut | rhs.Shortcut,
            Value = Value | rhs.Value,
            Expanded = Expanded | rhs.Expanded,
            Orientation = Orientation | rhs.Orientation,
            Live = Live | rhs.Live,
            Chart = Chart | rhs.Chart,
            LabelledBy = LabelledBy | rhs.LabelledBy,
        };

    internal Option<string> Spoken(QuantityFormat format) => Joined(Seq(Label, Value.Map(value => value.Spoken(format))).Somes());

    internal static Option<string> Joined(Seq<string> parts)
        => parts.Filter(static part => !string.IsNullOrWhiteSpace(part)).Strict() switch {
            [] => None,
            [var only] => only,
            var words => string.Join(' ', words),
        };
}

public sealed record ChartDescription(string Title, Seq<AxisDescription> Axes, Seq<SeriesDescription> Series) {
    public Option<string> Summary { get; init; }
}

public sealed record AxisDescription(Option<string> Title, Axis Axis) {
    public Seq<float> Gridlines { get; init; }
}

public sealed record SeriesDescription(string Label, Figure Figure);

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class AccessRole {
    public static readonly AccessRole Text = new(namedByContents: true);
    public static readonly AccessRole Image = new(namedByContents: false);
    public static readonly AccessRole Heading = new(namedByContents: true);
    public static readonly AccessRole Link = new(namedByContents: true);
    public static readonly AccessRole Button = new(namedByContents: true);
    public static readonly AccessRole MenuButton = new(namedByContents: true);
    public static readonly AccessRole PopUpButton = new(namedByContents: true);
    public static readonly AccessRole Disclosure = new(namedByContents: true);
    public static readonly AccessRole CheckBox = new(namedByContents: true);
    public static readonly AccessRole Switch = new(namedByContents: true);
    public static readonly AccessRole Radio = new(namedByContents: true);
    public static readonly AccessRole Tab = new(namedByContents: true);
    public static readonly AccessRole ListItem = new(namedByContents: true);
    public static readonly AccessRole TreeItem = new(namedByContents: true);
    public static readonly AccessRole GridCell = new(namedByContents: true);
    public static readonly AccessRole MenuItem = new(namedByContents: true);
    public static readonly AccessRole Slider = new(namedByContents: false);
    public static readonly AccessRole Handle = new(namedByContents: false);
    public static readonly AccessRole Separator = new(namedByContents: false);
    public static readonly AccessRole TextBox = new(namedByContents: false);
    public static readonly AccessRole ProgressBar = new(namedByContents: false);
    public static readonly AccessRole Group = new(namedByContents: false);
    public static readonly AccessRole ScrollArea = new(namedByContents: false);
    public static readonly AccessRole Status = new(namedByContents: false);
    public static readonly AccessRole Dialog = new(namedByContents: false);
    public static readonly AccessRole Popover = new(namedByContents: false);
    public static readonly AccessRole Tooltip = new(namedByContents: true);
    public static readonly AccessRole Toolbar = new(composite: true, namedByContents: false, None, picks: false);
    public static readonly AccessRole RadioGroup = new(Radio, picks: true);
    public static readonly AccessRole TabList = new(Tab, picks: false);
    public static readonly AccessRole List = new(ListItem, picks: false);
    public static readonly AccessRole Tree = new(TreeItem, picks: false);
    public static readonly AccessRole Row = new(GridCell, picks: false);
    public static readonly AccessRole Grid = new(Row, picks: false);
    public static readonly AccessRole Menu = new(MenuItem, picks: true);

    private AccessRole(bool namedByContents) : this(composite: false, namedByContents, None, picks: false) { }

    private AccessRole(AccessRole owns, bool picks) : this(composite: true, namedByContents: false, Some(owns), picks) { }

    internal bool Composite { get; }
    internal bool NamedByContents { get; }
    internal Option<AccessRole> Owns { get; }
    internal bool Picks { get; }
}

public closed record AccessValue {
    public string Spoken(QuantityFormat format)
        => this switch {
            Text { Value: var text } => text,
            Ranged { Value: var value, Min: var min, Max: var max, Axis: var axis } => axis
                .Map(held => held.Spoken((float)value, format))
                .IfNone(() => ((max - min, double.IsFinite(value)) switch {
                    ( > 0d, true) => (value - min) / (max - min),
                    _ => 0d,
                }).ToString("P0", format.Culture)),
            Point { Plane: var plane, At: var at } => plane.Spoken(at, format),
        };

    public sealed record Text(string Value) : AccessValue;

    public sealed record Ranged(double Value, double Min, double Max) : AccessValue {
        public Ranged(Axis axis, double value) : this(value, axis.Domain.Low, axis.Domain.High) => Axis = axis;

        public Option<Axis> Axis { get; private init; }
    }

    public sealed record Point(PlotPlane Plane, Vector2 At) : AccessValue;
}

[SmartEnum]
public sealed partial class AccessLive {
    public static readonly AccessLive Inherited = new(announces: false, interrupts: false);
    public static readonly AccessLive Polite = new(announces: true, interrupts: false);
    public static readonly AccessLive Assertive = new(announces: true, interrupts: true);

    public bool Announces { get; }
    public bool Interrupts { get; }

    public static AccessLive operator |(AccessLive left, AccessLive right) => left.Announces ? left : right;
}

[SmartEnum]
public sealed partial class Check {
    public static readonly Check Off = new(None);
    public static readonly Check On = new(Some(StyleState.Chosen));
    public static readonly Check Mixed = new(Some(StyleState.Mixed));

    internal Option<StyleState> State { get; }

    internal static Check Of(Option<bool> value) => value.Map(static on => on ? On : Off).IfNone(Mixed);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AccessValues {
    extension(AccessValue value) {
        public Option<AccessValue.Ranged> Range => Optional(value as AccessValue.Ranged);
    }
}
