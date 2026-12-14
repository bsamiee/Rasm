using System.Globalization;
using Eto.Drawing;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI.Rows;
using Rhino;
using Rhino.UI;
using UUIDNext;

namespace Rasm.RhinoCommon.UI;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ButtonDisplay {
    public static readonly ButtonDisplay Icon = new("control_only");
    public static readonly ButtonDisplay Text = new("text_only");
    public static readonly ButtonDisplay IconAndText = new("control_and_text");
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class RuiPlatforms {
    public static readonly RuiPlatforms Both = new("Both", "", "");
    public static readonly RuiPlatforms Mac = new("Mac", "macos", "_mac");
    public static readonly RuiPlatforms Windows = new("Win", "windows", "_win");

    public string PlatformName { get; }
    public string ResourceSuffix { get; }
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ToolbarSide {
    public static readonly ToolbarSide Top = new("Top", 59419u);
    public static readonly ToolbarSide Left = new("Left", 59420u);
    public static readonly ToolbarSide Right = new("Right", 59421u);
    public static readonly ToolbarSide Bottom = new("Bottom", 59422u);

    public uint Site { get; }
}

[SmartEnum]
public sealed partial class MacroEntry {
    public static readonly MacroEntry Cancelling = new("! ");
    public static readonly MacroEntry Nested = new("'");
    public static readonly MacroEntry Input = new("");

    public string Prefix { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ScriptValue {
    public string Text
        => Switch(
            named: static held => $"_{held.Value}",
            quoted: static held => $"\"{held.Value}\"",
            number: static held => held.Value.ToString(CultureInfo.InvariantCulture));

    public sealed record Named(string Value) : ScriptValue;

    public sealed record Quoted(string Value) : ScriptValue;

    public sealed record Number(double Value) : ScriptValue;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ScriptStep {
    public static ScriptStep Pause { get; } = new Literal(new ScriptValue.Named(nameof(Pause)));
    public static ScriptStep Enter { get; } = new Literal(new ScriptValue.Named(nameof(Enter)));

    public string Text
        => Switch(
            assign: static held => $"_{held.Option}={held.Value.Text}",
            literal: static held => held.Value.Text);

    public sealed record Assign(string Option, ScriptValue Value) : ScriptStep;

    public sealed record Literal(ScriptValue Value) : ScriptStep;
}

public sealed record Macro(string Command, Seq<ScriptStep> Steps) {
    public Macro(PlugInCommand command, Seq<ScriptStep> steps) : this(command.EnglishName, steps) => Registered = command;

    public string Command { get; } = Command;
    public MacroEntry Entry { get; init; } = MacroEntry.Cancelling;
    public bool Scripted { get; init; }
    public Option<PlugInCommand> Registered { get; private init; }

    public string Text => string.Join(' ', Seq(Scripted ? $"{Entry.Prefix}_-{Command}" : $"{Entry.Prefix}_{Command}") + Steps.Map(static step => step.Text));

    public IO<Unit> Run(RhinoDoc doc, Option<string> display = default) => Documents.RunScript(doc, Text, echo: false, display);
}

public sealed record ToolbarRow(CommandAppearance Appearance, Seq<Seq<Command<Macro>>> Groups);

public sealed record ToolbarTab(ToolbarRow Toolbar) {
    public Option<ToolbarGroupRow> Sidebar { get; init; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ToolbarPlacement {
    private ToolbarPlacement(ToolbarSide side) => Side = side;

    public ToolbarSide Side { get; }

    public sealed record Docked(ToolbarSide Side) : ToolbarPlacement(Side);

    public sealed record Floating(ToolbarSide Side, Option<Rectangle> Bounds = default) : ToolbarPlacement(Side);
}

public sealed record ToolbarGroupRow(CommandAppearance Appearance, IterableNE<ToolbarTab> Tabs) {
    public ToolbarPlacement Placement { get; init; } = new ToolbarPlacement.Docked(ToolbarSide.Top);
    public bool Visible { get; init; } = true;
    public bool HideSingleTab { get; init; }
    public Option<ToolbarRow> Selected { get; init; }
}

public sealed record MenuExtension {
    private MenuExtension(Seq<string> path, Seq<Seq<Command<Macro>>> groups) => (Path, Groups) = (path, groups);

    public Seq<string> Path { get; }
    public Seq<Seq<Command<Macro>>> Groups { get; }
    public RuiPlatforms Platforms { get; init; } = RuiPlatforms.Both;

    public static Fin<MenuExtension> Of(Seq<string> path, Seq<Seq<Command<Macro>>> groups)
        => Fault.Unless(path.Count > 1, RhinoReason.Invalid, path).Map(_ => new MenuExtension(path, groups));

    public string Text => string.Join("::", Path);
}

public sealed record RuiFile {
    public Seq<ToolbarRow> Toolbars { get; init; }
    public Seq<ToolbarGroupRow> Groups { get; init; }
    public Seq<MenuExtension> Extensions { get; init; }
    public Seq<Command<Macro>.Menu> Menus { get; init; }
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class MenuMark {
    public static readonly MenuMark Check = new("check", static (ui, held) => ui.Checked = held);
    public static readonly MenuMark Radio = new("radio", static (ui, held) => ui.RadioChecked = held);

    public Action<RuiUpdateUi, bool> Apply { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record MenuEntry {
    private MenuEntry(Guid id) => Id = id;

    public Guid Id { get; }

    internal Seq<Item> Items
        => Switch(
            separator: static _ => Seq<Item>(),
            item: static held => Seq(held),
            submenu: static held => held.Children.Bind(static child => child.Items));

    public sealed record Separator(Guid Id) : MenuEntry(Id);

    public sealed record Item(Guid Menu, Guid Id, Command<Macro>.Run Run, MenuMark Mark) : MenuEntry(Id);

    public sealed record Submenu(Guid Id, Command<Macro>.Menu Menu, Seq<MenuEntry> Children) : MenuEntry(Id);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Toolbars {

    // --- [IDENTIFIERS]

    public static Guid GroupId(Guid file, ToolbarGroupRow group) => Uuid.NewNameBased(file, $"tool_bar_group/{group.Appearance.Name}");

    public static Guid ExtensionsId(Guid file) => Uuid.NewNameBased(file, "extend_rhino_menus");

    public static Guid MenuId(Guid file, Command<Macro>.Menu menu) => Uuid.NewNameBased(file, $"menu/{menu.Appearance.Name}");

    public static Guid ItemId(Guid parent, string scope, int index) => Uuid.NewNameBased(parent, string.Create(CultureInfo.InvariantCulture, $"{scope}/{index}"));

    // --- [MENUS]

    public static Seq<MenuEntry> Entries(Guid file, MenuExtension extension) => Entries(ExtensionsId(file), extension.Groups, identity, extension.Text);

    public static Seq<MenuEntry> Entries(Guid file, Command<Macro>.Menu menu) => Entries(MenuId(file, menu), menu.Groups, run => run.Within(menu.Enabled));

    private static Seq<MenuEntry> Entries(Guid menu, Seq<Seq<Command<Macro>>> groups, Func<Command<Macro>.Run, Command<Macro>.Run> within, string scope = "menu_item")
        => groups.Map(group => group.Bind(command => command.Switch(
            (Menu: menu, Within: within),
            run: static (at, run) => Seq<Func<Guid, MenuEntry>>(id => new MenuEntry.Item(at.Menu, id, at.Within(run), MenuMark.Check)),
            choice: static (at, choice) => choice.Members.Map<Func<Guid, MenuEntry>>(member => id => new MenuEntry.Item(at.Menu, id, at.Within(member.Within(choice.Enabled)), MenuMark.Radio)),
            menu: static (at, sub) => Seq<Func<Guid, MenuEntry>>(id => new MenuEntry.Submenu(id, sub, Entries(id, sub.Groups, run => at.Within(run.Within(sub.Enabled))))))))
            .Intersperse(Seq<Func<Guid, MenuEntry>>(static id => new MenuEntry.Separator(id)))
            .Flatten()
            .Map((entry, index) => entry(ItemId(menu, scope, index)));

    // --- [RUNTIME]

    internal static IO<Unit> Registered(Option<RuiFile> toolbars)
        => toolbars.Traverse(static declared =>
            from file in IO.lift(static () => PlugInRegistry.Identity(Session.Assembly))
            let updates = (declared.Extensions.Bind(extension => Entries(file, extension)) + declared.Menus.Bind(menu => Entries(file, menu)))
                .Bind(static entry => entry.Items).Filter(static item => item.Run.Enabled.IsSome || item.Run.Marked.IsSome).Strict()
            from live in use(
                () => Atom(updates.ToFrozenDictionary(static item => item.Id, static item => (item, item.Run.Appearance.Text))),
                static held => held.Swap(static _ => FrozenDictionary<Guid, (MenuEntry.Item, string)>.Empty))
            let handler = Updated(live)
            from registered in IO.lift(Products.Each(updates, (item, index) => Fault.Unless(RuiUpdateUi.RegisterMenuItem(file, item.Menu, item.Id, handler), RhinoReason.Declined, item.Id, index)))
            let rows = declared.Groups
                .Filter(static row => OnHost(row.Appearance.Platforms) && toSeq(row.Tabs).Exists(static tab => OnHost(tab.Toolbar.Appearance.Platforms)))
                .Map(row => (Id: GroupId(file, row), row.Visible))
            from queued in when(!rows.IsEmpty,
                from post in Mailboxes.Idle<Unit, Unit>(_ => Placed(file, rows))
                let update = post(unit, unit)
                from attached in OperatingSystem.IsMacOS()
                    ? Subscriptions.RuiFiles.Of<RuiFileEvent.Opened>()
                        .Choose(raised => Conversions.Present(raised.File == file, unit))
                        .Attach(_ => update)
                    : IO.pure(unit)
                from requested in update
                select unit).As()
            select unit).As().Map(unit);

    private static bool OnHost(RuiPlatforms platform)
        => platform == RuiPlatforms.Both || (platform == RuiPlatforms.Mac ? OperatingSystem.IsMacOS() : OperatingSystem.IsWindows());

    private static IO<Unit> Placed(Guid file, Seq<(Guid Id, bool Visible)> rows) {
        IO<bool> layout = IO.lift(() =>
            (from groups in OpenGroups(file)
             let byId = toHashMap(groups.Map(static bar => (bar.Id, bar)))
             from matched in rows.Traverse(row => byId.Find(row.Id).Map(bar => (Group: bar, row.Visible))).As()
             select matched).Exists(Confirmed));
        return from placed in IO.lift(static () => Preference.Setting(SettingsNode.Current.Child(nameof(Toolbars)), nameof(Placed), fallback: false))
               from held in placed.Read
               from recorded in unless(held, layout.Bind(applied => when(applied, placed.Write(value: true)).As())).As()
               select unit;

        static bool Confirmed(Seq<(ToolbarGroup Group, bool Visible)> matched) {
            matched.Filter(static row => row.Group.Visible != row.Visible).Iter(static row => row.Group.Visible = row.Visible);
            return matched.ForAll(static row => row.Group.Visible == row.Visible);
        }
    }

    private static RuiUpdateUi.UpdateMenuItemEventHandler Updated(Atom<FrozenDictionary<Guid, (MenuEntry.Item Item, string Text)>> live)
        => (_, ui) => Session.Run(
            () => live.Value.TryGetValue(ui.MenuItemId, out (MenuEntry.Item Item, string Text) held) ? Stated(ui, held.Item, held.Text).RunSafe() : unit,
            unit);

    private static IO<Unit> Stated(RuiUpdateUi ui, MenuEntry.Item item, string text)
        => from scope in RowScope.Open(Optional(RhinoDoc.ActiveDoc), new CommitMode.Immediate())
           from enabled in scope.Holds(item.Run.Enabled)
           from marked in item.Run.Marked.Traverse(rule => rule.Holds(scope)).As()
           from written in IO.lift(() => {
               (ui.Enabled, ui.Text) = (enabled, text);
               marked.Iter(held => item.Mark.Apply(ui, held));
           })
           select unit;

    // --- [HOST_FILES]

    public static IO<Seq<ToolbarGroup>> Groups(Guid file)
        => IO.lift(() => OpenGroups(file).ToFin(Fault.Of(RhinoReason.Missing, file)));

    private static Option<Seq<ToolbarGroup>> OpenGroups(Guid file)
        => Conversions.Rows(RhinoApp.ToolbarFiles).Find(open => open.Id == file)
            .Map(static open => Conversions.Rows(toSeq(Range(0, open.GroupCount)).Map(open.GetGroup)));

    public static Preference<bool> Sidebar { get; } =
        Preference.Property(static () => ToolbarFileCollection.SidebarIsVisible, static shown => ToolbarFileCollection.SidebarIsVisible = shown);
}
