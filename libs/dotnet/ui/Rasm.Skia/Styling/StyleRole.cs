namespace Rasm.Skia.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class StyleRole {

    // --- [LINEAGE]

    public StyleRole() => Lineage = [this];

    public StyleRole(StyleRole origin) => Lineage = this.Cons(origin.Lineage);

    public Seq<StyleRole> Lineage { get; }

    public bool Is(StyleRole role) => Lineage.Exists(ancestor => ReferenceEquals(ancestor, role));

    // --- [SURFACES]

    public static readonly StyleRole Window = new();
    public static readonly StyleRole Accent = new();
    public static readonly StyleRole Panel = new();
    public static readonly StyleRole Toolbar = new();
    public static readonly StyleRole Strip = new(Toolbar);
    public static readonly StyleRole Actions = new();
    public static readonly StyleRole Header = new();
    public static readonly StyleRole Section = new();
    public static readonly StyleRole Tab = new();
    public static readonly StyleRole TabList = new();
    public static readonly StyleRole Switcher = new(TabList);
    public static readonly StyleRole Card = new();
    public static readonly StyleRole Body = new(Card);
    public static readonly StyleRole Dialog = new();
    public static readonly StyleRole Sheet = new();
    public static readonly StyleRole Sheets = new();
    public static readonly StyleRole Hud = new();
    public static readonly StyleRole Scrim = new();
    public static readonly StyleRole Popover = new();
    public static readonly StyleRole Tooltip = new();
    public static readonly StyleRole Tag = new(Tooltip);
    public static readonly StyleRole Menu = new();
    public static readonly StyleRole Well = new();
    public static readonly StyleRole Flex = new();

    // --- [CONTROLS]

    public static readonly StyleRole Button = new();
    public static readonly StyleRole Field = new();
    public static readonly StyleRole Toggle = new();
    public static readonly StyleRole Switch = new();
    public static readonly StyleRole Segment = new();
    public static readonly StyleRole Chip = new();
    public static readonly StyleRole Indicator = new();
    public static readonly StyleRole Divider = new();
    public static readonly StyleRole Scrollbar = new();
    public static readonly StyleRole Track = new();
    public static readonly StyleRole Span = new();
    public static readonly StyleRole Handle = new();
    public static readonly StyleRole EdgeHandle = new();
    public static readonly StyleRole Needle = new();
    public static readonly StyleRole Stop = new();
    public static readonly StyleRole Ring = new();
    public static readonly StyleRole Spinner = new();
    public static readonly StyleRole Selection = new();
    public static readonly StyleRole FocusRing = new();
    public static readonly StyleRole ChosenFill = new();

    // --- [TEXT]

    public static readonly StyleRole Label = new();
    public static readonly StyleRole Title = new();
    public static readonly StyleRole Headline = new();
    public static readonly StyleRole Caption = new();
    public static readonly StyleRole Placeholder = new();
    public static readonly StyleRole Quiet = new();
    public static readonly StyleRole Code = new();
    public static readonly StyleRole OverlayCaption = new();
    public static readonly StyleRole Keycap = new();
    public static readonly StyleRole Badge = new();
    public static readonly StyleRole Mark = new();
    public static readonly StyleRole Stat = new();
    public static readonly StyleRole Emphasis = new();
    public static readonly StyleRole Strong = new();
    public static readonly StyleRole Link = new();

    // --- [DATA]

    public static readonly StyleRole ListRow = new();
    public static readonly StyleRole Sentence = new();
    public static readonly StyleRole FieldRow = new();
    public static readonly StyleRole Cell = new();
    public static readonly StyleRole Gutter = new();
    public static readonly StyleRole Line = new();
    public static readonly StyleRole Lane = new();
    public static readonly StyleRole Port = new();
    public static readonly StyleRole Wire = new();
    public static readonly StyleRole Group = new();
    public static readonly StyleRole Grid = new();
    public static readonly StyleRole GridFine = new();
    public static readonly StyleRole Series = new();
    public static readonly StyleRole Trace = new();
    public static readonly StyleRole Tick = new();
    public static readonly StyleRole Crosshair = new();
    public static readonly StyleRole Readout = new();
    public static readonly StyleRole Legend = new();

    // --- [GLYPHS]

    public static readonly StyleRole Icon = new();
    public static readonly StyleRole Chevron = new(Icon);
    public static readonly StyleRole Checkmark = new(Icon);
    public static readonly StyleRole Dismiss = new(Icon);
    public static readonly StyleRole Magnifier = new(Icon);
    public static readonly StyleRole Add = new(Icon);
    public static readonly StyleRole Subtract = new(Icon);
    public static readonly StyleRole Overflow = new(Icon);
    public static readonly StyleRole Revert = new(Icon);
    public static readonly StyleRole Pin = new(Icon);
    public static readonly StyleRole Visibility = new(Icon);
    public static readonly StyleRole Lock = new(Icon);
    public static readonly StyleRole Status = new(Icon);
    public static readonly StyleRole Sorter = new(Icon);
    public static readonly StyleRole Grip = new(Icon);

    public static Seq<StyleRole> Declared { get; } = [
        Window, Accent, Panel, Toolbar, Strip, Actions, Header, Section, Tab, TabList, Switcher, Card, Body, Dialog, Sheet, Sheets, Hud, Scrim, Popover, Tooltip, Tag, Menu, Well, Flex,
        Button, Field, Toggle, Switch, Segment, Chip, Indicator, Divider, Scrollbar, Track, Span, Handle, EdgeHandle, Needle, Stop, Ring, Spinner, Selection, FocusRing, ChosenFill,
        Label, Title, Headline, Caption, Placeholder, Quiet, Code, OverlayCaption, Keycap, Badge, Mark, Stat, Emphasis, Strong, Link,
        ListRow, Sentence, FieldRow, Cell, Gutter, Line, Lane, Port, Wire, Group, Grid, GridFine, Series, Trace, Tick, Crosshair, Readout, Legend,
        Icon, Chevron, Checkmark, Dismiss, Magnifier, Add, Subtract, Overflow, Revert, Pin, Visibility, Lock, Status, Sorter, Grip,
    ];
}
