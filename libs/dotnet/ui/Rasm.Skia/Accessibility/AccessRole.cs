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
