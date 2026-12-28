using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Typography;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class AccessibilityRole {
    public static readonly AccessibilityRole Text = new(namedByContents: true);
    public static readonly AccessibilityRole Image = new(namedByContents: false);
    public static readonly AccessibilityRole Heading = new(namedByContents: true);
    public static readonly AccessibilityRole Link = new(namedByContents: true);
    public static readonly AccessibilityRole Button = new(namedByContents: true);
    public static readonly AccessibilityRole MenuButton = new(namedByContents: true);
    public static readonly AccessibilityRole PopUpButton = new(namedByContents: true);
    public static readonly AccessibilityRole Disclosure = new(namedByContents: true);
    public static readonly AccessibilityRole CheckBox = new(namedByContents: true);
    public static readonly AccessibilityRole Switch = new(namedByContents: true);
    public static readonly AccessibilityRole Radio = new(namedByContents: true, selectable: true);
    public static readonly AccessibilityRole Tab = new(namedByContents: true, selectable: true);
    public static readonly AccessibilityRole ListItem = new(namedByContents: true, selectable: true);
    public static readonly AccessibilityRole TreeItem = new(namedByContents: true, selectable: true);
    public static readonly AccessibilityRole GridCell = new(namedByContents: true, selectable: true);
    public static readonly AccessibilityRole MenuItem = new(namedByContents: true, selectable: true);
    public static readonly AccessibilityRole Slider = new(namedByContents: false);
    public static readonly AccessibilityRole Handle = new(namedByContents: false);
    public static readonly AccessibilityRole Separator = new(namedByContents: false);
    public static readonly AccessibilityRole TextBox = new(namedByContents: false);
    public static readonly AccessibilityRole ComboBox = new(namedByContents: false);
    public static readonly AccessibilityRole ProgressBar = new(namedByContents: false);
    public static readonly AccessibilityRole Group = new(namedByContents: false);
    public static readonly AccessibilityRole ScrollArea = new(namedByContents: false);
    public static readonly AccessibilityRole Status = new(namedByContents: false);
    public static readonly AccessibilityRole Dialog = new(namedByContents: false);
    public static readonly AccessibilityRole Popover = new(namedByContents: false);
    public static readonly AccessibilityRole Tooltip = new(namedByContents: true);
    public static readonly AccessibilityRole Toolbar = new(composite: true, namedByContents: false, None, picks: false, selectable: false);
    public static readonly AccessibilityRole RadioGroup = new(Radio, picks: true);
    public static readonly AccessibilityRole TabList = new(Tab, picks: false);
    public static readonly AccessibilityRole List = new(ListItem, picks: false);
    public static readonly AccessibilityRole Tree = new(TreeItem, picks: false);
    public static readonly AccessibilityRole Row = new(GridCell, picks: false, selectable: true);
    public static readonly AccessibilityRole Grid = new(Row, picks: false);
    public static readonly AccessibilityRole Menu = new(MenuItem, picks: true);

    public bool Composite { get; }
    internal bool NamedByContents { get; }
    public Option<AccessibilityRole> Owns { get; }
    internal bool Picks { get; }
    public bool Selectable { get; }

    private AccessibilityRole(bool namedByContents, bool selectable = false)
        : this(composite: false, namedByContents, None, picks: false, selectable) { }

    private AccessibilityRole(AccessibilityRole owns, bool picks, bool selectable = false)
        : this(composite: true, namedByContents: false, Some(owns), picks, selectable) { }

    public bool IsCollection => Owns.IsSome && this != Row;

    internal bool IsGridRow(Option<AccessibilityGrid> grid) => this == Row || (this == TreeItem && grid.Exists(static held => held.RowIndex.IsSome));

    public bool Toggleable => this == CheckBox || this == Switch;

    public bool AcceptsChild(AccessibilityRole child)
        => Owns == Some(child) || ((this == Menu || this == List) && child == CheckBox)
            || (this == Menu && child == Radio) || (this == Grid && child == GridCell);
}

public sealed record AccessibilityProperties : Monoid<AccessibilityProperties> {
    public static AccessibilityProperties Empty { get; } = new();

    public Option<AccessibilityRole> Role { get; init; }
    public Option<string> Label { get; init; }
    public Option<string> Help { get; init; }
    public Option<Shortcut> Shortcut { get; init; }
    [Description("The value in words. A range without words is spoken as a percentage")]
    public Option<string> Value { get; init; }
    public Option<AccessibilityRange> Range { get; init; }
    public Option<string> StatusText { get; init; }
    [Description("Why the value is refused. It is announced as it appears")]
    public Option<Error> Refused { get; init; }
    public bool Required { get; init; }
    public Option<bool> Expanded { get; init; }
    public Option<PhysicalAxis> Orientation { get; init; }
    public Option<LiveRegion> Live { get; init; }
    public Option<ChartDescription> Chart { get; init; }

    // --- [TEXT]

    public Option<string> Placeholder { get; init; }
    public bool ReadOnly { get; init; }
    public bool MultiLine { get; init; }
    public bool Secret { get; init; }
    [Description("With it, the text of a view drawn by hand is read by character, word and line")]
    public Option<TextSelection> Selection { get; init; }

    // --- [COLLECTIONS]

    public Option<int> PositionInSet { get; init; }
    public Option<int> SetSize { get; init; }
    public Option<int> Level { get; init; }
    public bool Selected { get; init; }
    public Option<int> SelectedCount { get; init; }
    public bool MultiSelectable { get; init; }
    public Option<AccessibilityGrid> Grid { get; init; }

    // --- [RELATIONS]

    public Option<Key> LabelledBy { get; init; }
    public Option<Key> DescribedBy { get; init; }
    public Option<Key> ErrorMessage { get; init; }
    public Option<Key> Controls { get; init; }
    public Option<Key> ActiveDescendant { get; init; }
    public Seq<Key> Owns { get; init; }

    public Seq<Key> Linked => (Controls.ToSeq() + DescribedBy.ToSeq() + ErrorMessage.ToSeq() + Owns).Distinct().Strict();

    // --- [WORDS]

    internal Option<string> Refusal => Refused.Bind(static error => Optional(error.Message.TrimOrNullify()));

    public Option<string> Description => Refusal || Help || Chart.Bind(static chart => chart.Summary);

    public Option<string> Status => Joined(Refusal.ToSeq() + StatusText.ToSeq(), distinct: true);

    public Option<string> Text(QuantityFormat format) => Value || Range.Map(range => range.Share(format));

    public Option<string> Spoken(QuantityFormat format) => Joined(Seq(Label, Secret ? None : Text(format), StatusText, Refusal).Somes(), distinct: true);

    public static Option<string> Joined(Seq<string> parts, bool distinct = false) {
        Seq<string> words = parts.Filter(static part => !string.IsNullOrWhiteSpace(part));
        return Optional(string.Join(' ', distinct ? words.AsEnumerable().Distinct(StringComparer.Ordinal) : words.AsEnumerable()).TrimOrNullify());
    }

    // --- [COMBINATION]

    public AccessibilityProperties Describing(Bound value)
        => (this with { Refused = value.Refused | Refused }).Combine(new() { Label = value.Name, Help = value.Help });

    public AccessibilityProperties Combine(AccessibilityProperties rhs)
        => ReferenceEquals(this, Empty) ? rhs
            : ReferenceEquals(rhs, Empty) ? this
            : new() {
                Role = Role | rhs.Role,
                Label = Label | rhs.Label,
                Help = Help | rhs.Help,
                Shortcut = Shortcut | rhs.Shortcut,
                Value = Value | rhs.Value,
                Range = Merged(Range, rhs.Range),
                StatusText = StatusText | rhs.StatusText,
                Refused = Refused | rhs.Refused,
                Required = Required || rhs.Required,
                Expanded = Expanded | rhs.Expanded,
                Orientation = Orientation | rhs.Orientation,
                Live = Live | rhs.Live,
                Chart = Chart | rhs.Chart,
                Placeholder = Placeholder | rhs.Placeholder,
                ReadOnly = ReadOnly || rhs.ReadOnly,
                MultiLine = MultiLine || rhs.MultiLine,
                Secret = Secret || rhs.Secret,
                Selection = Selection | rhs.Selection,
                PositionInSet = PositionInSet | rhs.PositionInSet,
                SetSize = SetSize | rhs.SetSize,
                Level = Level | rhs.Level,
                Selected = Selected || rhs.Selected,
                SelectedCount = SelectedCount | rhs.SelectedCount,
                MultiSelectable = MultiSelectable || rhs.MultiSelectable,
                Grid = Merged(Grid, rhs.Grid),
                LabelledBy = LabelledBy | rhs.LabelledBy,
                DescribedBy = DescribedBy | rhs.DescribedBy,
                ErrorMessage = ErrorMessage | rhs.ErrorMessage,
                Controls = Controls | rhs.Controls,
                ActiveDescendant = ActiveDescendant | rhs.ActiveDescendant,
                Owns = (Owns + rhs.Owns).Distinct().Strict(),
            };

    internal static Option<T> Merged<T>(Option<T> left, Option<T> right) where T : Semigroup<T>
        => left.Bind(first => right.Map(first.Combine)) || left || right;
}

[SmartEnum]
public sealed partial class LiveRegion {
    public static readonly LiveRegion Polite = new();
    public static readonly LiveRegion Assertive = new();
}

public sealed record AccessibilityRange(double Value, double Min, double Max) : Semigroup<AccessibilityRange> {
    public Option<double> SmallStep { get; init; }
    public Option<double> LargeStep { get; init; }
    internal bool Settable { get; init; }

    public bool Accepts(double value) => double.IsFinite(value) && value >= Min && value <= Max;

    internal string Share(QuantityFormat format)
        => format.Write(Scale.Percent.Notation, double.IsFinite(Value) && double.IsFinite(Min) && double.IsFinite(Max) && Max > Min
            ? double.IsFinite(Max - Min) ? (Value - Min) / (Max - Min) : (Value * 0.5d - Min * 0.5d) / (Max * 0.5d - Min * 0.5d)
            : 0d);

    public AccessibilityRange Combine(AccessibilityRange rhs) => this with { SmallStep = SmallStep | rhs.SmallStep, LargeStep = LargeStep | rhs.LargeStep };
}

public sealed record AccessibilityGrid : Semigroup<AccessibilityGrid> {
    public Option<int> RowCount { get; init; }
    public Option<int> ColumnCount { get; init; }
    public Option<int> RowIndex { get; init; }
    public Option<int> ColumnIndex { get; init; }
    public int RowSpan { get; init; } = 1;
    public int ColumnSpan { get; init; } = 1;
    public bool IsHeader { get => field || HeaderAxis.IsSome; init; }
    public Option<PhysicalAxis> HeaderAxis { get; init; }

    internal bool IsContainer => RowCount.IsSome || ColumnCount.IsSome;

    internal Option<int> Count(PhysicalAxis along) => along.Map(horizontal: ColumnCount, vertical: RowCount);

    public Option<int> Index(PhysicalAxis along) => along.Map(horizontal: ColumnIndex, vertical: RowIndex).Filter(static index => index >= 0);

    public int Span(PhysicalAxis along) => int.Max(1, along.Map(horizontal: ColumnSpan, vertical: RowSpan));

    internal bool Overlaps(PhysicalAxis along, int position, int span = 1)
        => Index(along).Exists(start => start < (long)position + int.Max(1, span) && position < (long)start + Span(along));

    internal bool Covers(int row, int column) => Overlaps(PhysicalAxis.Vertical, row) && Overlaps(PhysicalAxis.Horizontal, column);

    internal Option<int> End(PhysicalAxis along) => Index(along).Map(start => int.CreateSaturating((long)start + Span(along)));

    public AccessibilityGrid Combine(AccessibilityGrid rhs)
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

public sealed record ChartDescription(string Title, Seq<(PhysicalAxis Along, Axis Axis, Option<string> Title)> Axes, Seq<(string Label, Figure Figure, PlotPlane Plane)> Series) {
    public Option<string> Summary { get; init; }
    [Description("Where the lines of the grid cross each axis, read from the plot")]
    public HashMap<PhysicalAxis, Seq<float>> Gridlines { get; init; }
}
