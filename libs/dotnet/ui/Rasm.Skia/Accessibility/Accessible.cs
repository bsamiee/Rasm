using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Typography;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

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
    public static readonly AccessRole Radio = new(namedByContents: true, selectable: true);
    public static readonly AccessRole Tab = new(namedByContents: true, selectable: true);
    public static readonly AccessRole ListItem = new(namedByContents: true, selectable: true);
    public static readonly AccessRole TreeItem = new(namedByContents: true, selectable: true);
    public static readonly AccessRole GridCell = new(namedByContents: true, selectable: true);
    public static readonly AccessRole MenuItem = new(namedByContents: true, selectable: true);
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
    public static readonly AccessRole Toolbar = new(composite: true, namedByContents: false, None, picks: false, selectable: false);
    public static readonly AccessRole RadioGroup = new(Radio, picks: true);
    public static readonly AccessRole TabList = new(Tab, picks: false);
    public static readonly AccessRole List = new(ListItem, picks: false);
    public static readonly AccessRole Tree = new(TreeItem, picks: false);
    public static readonly AccessRole Row = new(GridCell, picks: false, selectable: true);
    public static readonly AccessRole Grid = new(Row, picks: false);
    public static readonly AccessRole Menu = new(MenuItem, picks: true);

    public bool Composite { get; }
    internal bool NamedByContents { get; }
    public Option<AccessRole> Owns { get; }
    internal bool Picks { get; }
    public bool Selectable { get; }

    private AccessRole(bool namedByContents, bool selectable = false)
        : this(composite: false, namedByContents, None, picks: false, selectable) { }

    private AccessRole(AccessRole owns, bool picks, bool selectable = false)
        : this(composite: true, namedByContents: false, Some(owns), picks, selectable) { }

    public bool IsCollection => Owns.IsSome && this != Row;

    internal bool IsGridRow(Option<AccessGrid> grid) => this == Row || (this == TreeItem && grid.Exists(static held => held.RowIndex.IsSome));

    public bool Toggleable => this == CheckBox || this == Switch;

    public bool AcceptsChild(AccessRole child)
        => Owns == Some(child) || ((this == Menu || this == List) && child == CheckBox)
            || (this == Menu && child == Radio) || (this == Grid && child == GridCell);
}

public sealed record AccessText {
    public bool ReadOnly { get; init; }
    public bool MultiLine { get; init; }
    public bool Secret { get; init; }
    public Option<string> Placeholder { get; init; }
    public Option<int> MaxLength { get; init; }
    public Option<TextSelection> Selection { get; init; }
}

public sealed record AccessRange(double Value, double Min, double Max) : Semigroup<AccessRange> {
    public Option<double> SmallStep { get; init; }
    public Option<double> LargeStep { get; init; }
    public bool Settable { get; init; }
    public Option<string> Description { get; init; }

    public bool Accepts(double value) => Settable && double.IsFinite(value) && value >= Min && value <= Max;

    public AccessRange Combine(AccessRange rhs)
        => this with {
            SmallStep = SmallStep | rhs.SmallStep,
            LargeStep = LargeStep | rhs.LargeStep,
            Settable = Settable || rhs.Settable,
            Description = Description | rhs.Description,
        };
}

public sealed record AccessGrid : Semigroup<AccessGrid> {
    public Option<int> RowCount { get; init; }
    public Option<int> ColumnCount { get; init; }
    public Option<int> RowIndex { get; init; }
    public Option<int> ColumnIndex { get; init; }
    public int RowSpan { get; init; } = 1;
    public int ColumnSpan { get; init; } = 1;
    public bool IsHeader { get => field || HeaderAxis.IsSome; init; }
    public Option<PhysicalAxis> HeaderAxis { get; init; }

    internal bool IsContainer => RowCount.IsSome || ColumnCount.IsSome;

    public Option<int> Count(PhysicalAxis along) => along.Map(horizontal: ColumnCount, vertical: RowCount);

    public Option<int> Index(PhysicalAxis along)
        => along.Map(horizontal: ColumnIndex, vertical: RowIndex).Filter(static index => index >= 0);

    public int Span(PhysicalAxis along) => int.Max(1, along.Map(horizontal: ColumnSpan, vertical: RowSpan));

    public bool Overlaps(PhysicalAxis along, int position, int span = 1)
        => Index(along).Exists(start => start < (long)position + int.Max(1, span) && position < (long)start + Span(along));

    public bool Covers(int row, int column) => Overlaps(PhysicalAxis.Vertical, row) && Overlaps(PhysicalAxis.Horizontal, column);

    public Option<int> End(PhysicalAxis along) => Index(along).Map(start => int.CreateSaturating((long)start + Span(along)));

    public AccessGrid Combine(AccessGrid rhs)
        => new() {
            RowCount = RowCount | rhs.RowCount,
            ColumnCount = ColumnCount | rhs.ColumnCount,
            RowIndex = RowIndex | rhs.RowIndex,
            ColumnIndex = ColumnIndex | rhs.ColumnIndex,
            RowSpan = RowSpan > 1 ? RowSpan : rhs.RowSpan,
            ColumnSpan = ColumnSpan > 1 ? ColumnSpan : rhs.ColumnSpan,
            IsHeader = IsHeader || rhs.IsHeader,
            HeaderAxis = HeaderAxis | rhs.HeaderAxis,
        };
}

public sealed record AccessSet : Semigroup<AccessSet> {
    public Option<int> PositionInSet { get; init; }
    public Option<int> SetSize { get; init; }
    public Option<int> Level { get; init; }
    public Option<Key> VirtualKey { get; init; }
    public Option<int> SelectedCount { get; init; }
    public bool MultiSelectable { get; init; }
    public bool Selected { get; init; }

    public AccessSet Combine(AccessSet rhs)
        => new() {
            PositionInSet = PositionInSet | rhs.PositionInSet,
            SetSize = SetSize | rhs.SetSize,
            Level = Level | rhs.Level,
            VirtualKey = VirtualKey | rhs.VirtualKey,
            SelectedCount = SelectedCount | rhs.SelectedCount,
            MultiSelectable = MultiSelectable || rhs.MultiSelectable,
            Selected = Selected || rhs.Selected,
        };
}

public sealed record AccessRelations : Semigroup<AccessRelations> {
    public Option<Key> Controls { get; init; }
    public Option<Key> DescribedBy { get; init; }
    public Option<Key> ErrorMessage { get; init; }
    public Option<Key> ActiveDescendant { get; init; }
    public Seq<Key> Owns { get; init; }

    public Seq<Key> Linked => (Controls.ToSeq() + DescribedBy.ToSeq() + ErrorMessage.ToSeq() + Owns).Distinct().Strict();

    public AccessRelations Combine(AccessRelations rhs)
        => new() {
            Controls = Controls | rhs.Controls,
            DescribedBy = DescribedBy | rhs.DescribedBy,
            ErrorMessage = ErrorMessage | rhs.ErrorMessage,
            ActiveDescendant = ActiveDescendant | rhs.ActiveDescendant,
            Owns = (Owns + rhs.Owns).Distinct().Strict(),
        };
}

public sealed record AccessValidation(bool Invalid) : Semigroup<AccessValidation> {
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

    public Option<AccessRole> Role { get; init; }
    public Option<string> Label { get; init; }
    public Option<string> Help { get; init; }
    public Option<Shortcut> Shortcut { get; init; }
    public Option<AccessValue> Value { get; init; }
    public Option<bool> Expanded { get; init; }
    public Option<PhysicalAxis> Orientation { get; init; }
    public AccessLive Live { get; init; } = AccessLive.Inherited;
    public Option<ChartDescription> Chart { get; init; }
    public Option<Key> LabelledBy { get; init; }
    public Option<AccessText> Text { get; init; }
    public Option<AccessRange> Range { get; init; }
    public Option<AccessGrid> Grid { get; init; }
    public Option<AccessSet> Collection { get; init; }
    public Option<AccessRelations> Relations { get; init; }
    public Option<AccessValidation> Validation { get; init; }
    public Option<string> StatusText { get; init; }

    public Accessible Combine(Accessible rhs)
        => ReferenceEquals(this, Derived) ? rhs
            : ReferenceEquals(rhs, Derived) ? this
            : new() {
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
                Range = Merge(Range, rhs.Range),
                Grid = Merge(Grid, rhs.Grid),
                Collection = Merge(Collection, rhs.Collection),
                Relations = Merge(Relations, rhs.Relations),
                Validation = Merge(Validation, rhs.Validation),
                StatusText = StatusText | rhs.StatusText,
            };

    public Accessible Describing(Bound value)
        => Refused(value.Refused).Combine(this).Combine(Derived with { Label = value.Name, Help = value.Help });

    public static Accessible Refused(Option<Error> reason)
        => reason.Map(static error => Derived with {
            Help = error.Message,
            Validation = new AccessValidation(Invalid: true) { Message = error.Message },
        }).IfNone(Derived);

    internal static Option<T> Merge<T>(Option<T> left, Option<T> right) where T : Semigroup<T>
        => left.Bind(first => right.Map(first.Combine)) || left || right;

    public Option<string> Spoken(QuantityFormat format, bool secret = false) {
        bool exposed = !secret && Text.ForAll(static text => !text.Secret);
        Option<string> value = exposed ? (Value || Range.Map<AccessValue>(static range =>
            new AccessValue.Ranged(range.Value, range.Min, range.Max) { Description = range.Description })).Map(held => held.Spoken(format)) : None;
        return Joined(Seq(Label, value, StatusText, exposed ? ValidationMessage : None).Somes(), distinct: true);
    }

    public Option<string> Status(Option<string> introduction = default)
        => Joined(Seq(introduction, ValidationMessage, StatusText).Somes(), distinct: true);

    private Option<string> ValidationMessage => Validation.Filter(static held => held.Invalid).Bind(static held => held.Message);

    public static Option<string> Joined(Seq<string> parts, bool distinct = false) {
        Seq<string> words = parts.Filter(static part => !string.IsNullOrWhiteSpace(part));
        return Optional(string.Join(' ', distinct ? words.AsEnumerable().Distinct(StringComparer.Ordinal) : words.AsEnumerable()).TrimOrNullify());
    }
}

public sealed record ChartDescription(string Title, Seq<AxisDescription> Axes, Seq<SeriesDescription> Series) {
    public Option<string> Summary { get; init; }
}

public sealed record AxisDescription(Option<string> Title, Axis Axis) {
    public Option<PhysicalAxis> Along { get; init; }
    public Seq<float> Gridlines { get; init; }
}

public sealed record SeriesDescription(string Label, Figure Figure);

public closed record AccessValue {
    public sealed record Text(string Value) : AccessValue;

    public sealed record Ranged(double Value, double Min, double Max) : AccessValue {
        public Ranged(Axis axis, double value) : this(value, axis.Domain.Low, axis.Domain.High) => Axis = axis;

        public Option<Axis> Axis { get; private init; }
        public Option<string> Description { get; init; }
    }

    public sealed record Point(PlotPlane Plane, Vector2 At) : AccessValue;

    public string Spoken(QuantityFormat format)
        => this switch {
            Text { Value: var text } => text,
            Ranged { Value: var value, Min: var min, Max: var max, Axis: var axis, Description: var description } =>
                (description || axis.Map(held => held.Spoken((float)value, format)))
                .IfNone(() => format.Write(Scale.Percent.Notation, double.IsFinite(value) && double.IsFinite(min) && double.IsFinite(max) && max > min
                    ? double.IsFinite(max - min) ? (value - min) / (max - min) : (value * 0.5d - min * 0.5d) / (max * 0.5d - min * 0.5d)
                    : 0d)),
            Point { Plane: var plane, At: var at } => plane.Spoken(at, format),
        };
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
