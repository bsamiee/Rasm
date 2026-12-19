using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;

namespace Rasm.UI.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum AccessChangeKind : uint {
    None = 0u,
    Role = 1u << 0,
    Label = 1u << 1,
    Help = 1u << 2,
    Validation = 1u << 3,
    Value = 1u << 4,
    Text = 1u << 5,
    Selection = 1u << 6,
    Range = 1u << 7,
    Expanded = 1u << 8,
    Enabled = 1u << 9,
    Actions = 1u << 10,
    Structure = 1u << 11,
    Geometry = 1u << 12,
    Relations = 1u << 13,
    Live = 1u << 14,
    Collection = 1u << 15,
    Grid = 1u << 16,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AccessText {
    public bool Editable { get; init; }
    public bool ReadOnly { get; init; }
    public bool MultiLine { get; init; }
    public bool Secret { get; init; }
    public Option<string> Placeholder { get; init; }
    public Option<int> MaxLength { get; init; }
    public Option<(int Start, int End)> Selection { get; init; }
    public Option<(int Start, int End)> Marked { get; init; }
    public CaretAffinity Affinity { get; init; } = CaretAffinity.Leading;
    public Seq<ImeClause> Clauses { get; init; }
    public int LineCount { get; init; } = 1;
    public bool Invalid { get; init; }
}

public sealed record AccessRange(double Value, double Min, double Max) {
    public Option<double> SmallStep { get; init; }
    public Option<double> LargeStep { get; init; }
    public bool Settable { get; init; }
    public Option<string> Description { get; init; }
}

public sealed record AccessGrid {
    public Option<int> RowCount { get; init; }
    public Option<int> ColumnCount { get; init; }
    public Option<int> RowIndex { get; init; }
    public Option<int> ColumnIndex { get; init; }
    public int RowSpan { get; init; } = 1;
    public int ColumnSpan { get; init; } = 1;
    public bool IsHeader { get; init; }

    public AccessGrid Combine(AccessGrid rhs)
        => new() {
            RowCount = RowCount | rhs.RowCount,
            ColumnCount = ColumnCount | rhs.ColumnCount,
            RowIndex = RowIndex | rhs.RowIndex,
            ColumnIndex = ColumnIndex | rhs.ColumnIndex,
            RowSpan = RowSpan > 1 ? RowSpan : rhs.RowSpan,
            ColumnSpan = ColumnSpan > 1 ? ColumnSpan : rhs.ColumnSpan,
            IsHeader = IsHeader || rhs.IsHeader,
        };
}

public sealed record AccessCollection {
    public Option<int> PositionInSet { get; init; }
    public Option<int> SetSize { get; init; }
    public Option<int> Level { get; init; }
    public Option<Key> VirtualKey { get; init; }
    public bool Virtualized { get; init; }
    public bool MultiSelectable { get; init; }
    public bool Selected { get; init; }

    public AccessCollection Combine(AccessCollection rhs)
        => new() {
            PositionInSet = PositionInSet | rhs.PositionInSet,
            SetSize = SetSize | rhs.SetSize,
            Level = Level | rhs.Level,
            VirtualKey = VirtualKey | rhs.VirtualKey,
            Virtualized = Virtualized || rhs.Virtualized,
            MultiSelectable = MultiSelectable || rhs.MultiSelectable,
            Selected = Selected || rhs.Selected,
        };
}

public sealed record AccessRelations {
    public Option<Key> Controls { get; init; }
    public Option<Key> DescribedBy { get; init; }
    public Option<Key> ErrorMessage { get; init; }
    public Option<Key> ActiveDescendant { get; init; }
    public Seq<Key> Owns { get; init; }

    public AccessRelations Combine(AccessRelations rhs)
        => new() {
            Controls = Controls | rhs.Controls,
            DescribedBy = DescribedBy | rhs.DescribedBy,
            ErrorMessage = ErrorMessage | rhs.ErrorMessage,
            ActiveDescendant = ActiveDescendant | rhs.ActiveDescendant,
            Owns = Owns.IsEmpty ? rhs.Owns : rhs.Owns.IsEmpty ? Owns : (Owns + rhs.Owns).Distinct().Strict(),
        };
}

public sealed record AccessValidation(bool Invalid) {
    public Option<string> Message { get; init; }
    public bool Required { get; init; }

    public AccessValidation Combine(AccessValidation rhs)
        => new(Invalid || rhs.Invalid) {
            Message = Message | rhs.Message,
            Required = Required || rhs.Required,
        };
}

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
    public Option<AccessText> Text { get; init; }
    public Option<AccessRange> Range { get; init; }
    public Option<AccessGrid> Grid { get; init; }
    public Option<AccessCollection> Collection { get; init; }
    public Option<AccessRelations> Relations { get; init; }
    public Option<AccessValidation> Validation { get; init; }
    public Option<string> StatusText { get; init; }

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
            Text = Text | rhs.Text,
            Range = Range | rhs.Range,
            Grid = CombineOption(Grid, rhs.Grid, static (left, right) => left.Combine(right)),
            Collection = CombineOption(Collection, rhs.Collection, static (left, right) => left.Combine(right)),
            Relations = CombineOption(Relations, rhs.Relations, static (left, right) => left.Combine(right)),
            Validation = CombineOption(Validation, rhs.Validation, static (left, right) => left.Combine(right)),
            StatusText = StatusText | rhs.StatusText,
        };

    private static Option<T> CombineOption<T>(Option<T> left, Option<T> right, Func<T, T, T> combine)
        => (left, right) switch {
            ( { IsSome: true }, { IsSome: true }) => left.Bind(first => right.Map(second => combine(first, second))),
            _ => left | right,
        };

    internal Option<string> Spoken(QuantityFormat format)
        => Joined(Seq(Label, Value.Map(value => value.Spoken(format)), StatusText, Validation.Filter(static held => held.Invalid).Bind(static held => held.Message)).Somes());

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
    public Option<PhysicalAxis> Along { get; init; }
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
            Ranged { Value: var value, Min: var min, Max: var max, Axis: var axis, Description: var description } =>
                (description || axis.Map(held => held.Spoken((float)value, format)))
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
        public Option<string> Description { get; init; }
        public bool Settable { get; internal init; }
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
