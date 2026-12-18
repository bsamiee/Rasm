using System.Globalization;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.UI;
using UUIDNext;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class DockSide {
    public static readonly DockSide Top = new(nameof(Top));
    public static readonly DockSide Left = new(nameof(Left));
    public static readonly DockSide Right = new(nameof(Right));
    public static readonly DockSide Bottom = new(nameof(Bottom));
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class FlyoutStyle {
    public static readonly FlyoutStyle Normal = new(nameof(Normal), None, "normal");
    public static readonly FlyoutStyle LastUsed = new(nameof(LastUsed), None, "floattotop");
    public static readonly FlyoutStyle Sticky = new(nameof(Sticky), Some("sticky"), "normal");
    public static readonly FlyoutStyle Combo = new(nameof(Combo), Some("combo"), "normal");

    public Option<string> ButtonStyle { get; }
    public string LinkStyle { get; }
}

public closed record ToolbarPlacement {
    public sealed record Docked(DockSide Side) : ToolbarPlacement;

    public sealed record Floating(DockSide Returns) : ToolbarPlacement {
        public Option<System.Drawing.Rectangle> Bounds { get; init; }
    }
}

public sealed record ToolbarDefinition(Presentation Presentation, Seq<Seq<CommandItem<Macro>>> Groups) {
    public Guid Id(Guid file) => Uuid.NewNameBased(file, $"tool_bar/{Presentation.Name}");
}

public sealed record ToolbarTab(ToolbarDefinition Toolbar) {
    public Option<Guid> Identity { get; init; }
    public bool AsMenu { get; init; }
    public Option<ToolbarContainer> Sidebar { get; init; }

    public Guid Id(Guid container, int index)
        => Identity.IfNone(() => RuiFile.ItemId(container, "tool_bar_group_item", index));
}

public sealed record ToolbarContainer(Presentation Presentation, IterableNE<ToolbarTab> Tabs) {
    public ToolbarPlacement Placement { get; init; } = new ToolbarPlacement.Docked(DockSide.Top);
    public bool Visible { get; init; } = true;
    public bool HidesSingleTab { get; init; }
    public Option<ToolbarDefinition> Selected { get; init; }

    public Guid Id(Guid file) => Uuid.NewNameBased(file, $"tool_bar_group/{Presentation.Name}");

    public Guid DockBarId(Guid file) => DockBarOf(Id(file));

    internal static Guid DockBarOf(Guid container) => Uuid.NewNameBased(container, "dock_bar");
}

public sealed record RuiFile {

    // --- [CONTENTS]

    public Seq<ToolbarContainer> Containers { get; init; }
    public Seq<ToolbarDefinition> Toolbars { get; init; }
    public Seq<MenuExtension> Extensions { get; init; }
    public Seq<CommandItem<Macro>.Menu> Menus { get; init; }

    // --- [IDENTIFIERS]

    public static Guid ExtensionsId(Guid file) => Uuid.NewNameBased(file, "extend_rhino_menus");

    public static Guid MenuId(Guid file, CommandItem<Macro>.Menu menu) => Uuid.NewNameBased(file, $"menu/{menu.Presentation.Name}");

    public static Guid ItemId(Guid parent, string scope, int index) => Uuid.NewNameBased(parent, string.Create(CultureInfo.InvariantCulture, $"{scope}/{index}"));

    // --- [REGISTRATION]

    private static readonly Atom<HashSet<(Guid File, Guid Menu, Guid Item)>> s_registered = Atom(HashSet<(Guid, Guid, Guid)>());
    private static readonly Atom<HashMap<(Guid File, Guid Menu, Guid Item), MenuEntry<Macro>.Item>> s_active =
        Atom(HashMap<(Guid, Guid, Guid), MenuEntry<Macro>.Item>());

    public IO<Unit> Register
        => unless(IO.lift(static () => RhinoApp.IsRunningHeadless), Scopes.Owned(
            from file in IO.lift(static () => Session.Product)
            let items = (Extensions.Filter(static extension => extension.Platforms.IsCurrent).Bind(extension => MenuEntry.Of(file, extension))
                        + Menus.Filter(static menu => menu.Presentation.Platforms.IsCurrent).Bind(menu => MenuEntry.Of(file, menu)))
                    .Bind(static entry => entry.Items)
                    .Distinct()
                    .Filter(static item => item.Run.Enabled.IsSome || item.Run.Marked.IsSome)
                    .Strict()
            from unique in IO.lift(Conversions.Unique(items, static item => item.Id))
            let routes = unique.Map(item => (Key: (file, item.Menu, item.Id), Item: item)).Strict()
            from activated in Scopes.Acquired(
                IO.lift(() => Fault.Unless(routes.ForAll(row => !s_active.Value.ContainsKey(row.Key)), RhinoReason.Taken, file)
                    .Map(_ => s_active.Swap(held => held.AddRange(routes)))),
                _ => IO.lift(() => s_active.Swap(held => held.RemoveRange(routes.Map(static row => row.Key)))).Map(unit).OnMainThread)
            from registered in IO.lift(() => Calls.Each(routes, (route, index) =>
                Fault.Unless(Registered(route.Key), RhinoReason.Declined, route.Key, index)))
            select unit).Map(unit)).As().OnMainThread.Scoped();

    private static bool Registered((Guid File, Guid Menu, Guid Item) key)
        => s_registered.Value.Contains(key)
            || RuiUpdateUi.RegisterMenuItem(key.File, key.Menu, key.Item, Updated) && s_registered.Swap(held => held.Add(key)).Contains(key);

    private static void Updated(object? sender, RuiUpdateUi ui)
        => s_active.Value.Find((ui.FileId, ui.MenuId, ui.MenuItemId)).Iter(item =>
            Session.Run(Updated(item, ui)).IfFail(_ => { ui.Enabled = false; return unit; }));

    private static IO<Unit> Updated(MenuEntry<Macro>.Item item, RuiUpdateUi ui)
        => from doc in IO.lift(static () => Optional(RhinoDoc.ActiveDoc))
           from state in item.Run.Read(doc)
           from shown in IO.lift(() => {
               ui.Enabled = state.Enabled;
               state.Marked.Iter(held => item.Mark.Apply(ui, held));
           })
           select unit;
}
