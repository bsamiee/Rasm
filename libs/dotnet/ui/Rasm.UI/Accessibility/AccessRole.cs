namespace Rasm.UI.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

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
