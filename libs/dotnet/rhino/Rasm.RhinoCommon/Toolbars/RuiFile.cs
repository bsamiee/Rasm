using System.Collections.Concurrent;
using System.Globalization;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.UI;
using UUIDNext;

namespace Rasm.RhinoCommon.Toolbars;

// --- [TYPES] ---------------------------------------------------------------------------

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

public sealed record ToolbarDefinition(CommandPresentation Presentation, Seq<Seq<CommandItem<Macro>>> Groups) {
    public Guid Id(Guid file) => Uuid.NewNameBased(file, $"tool_bar/{Presentation.Name}");
}

public sealed record ToolbarTab(ToolbarDefinition Toolbar) {
    public Option<Guid> Identity { get; init; }
    public bool AsMenu { get; init; }
    public Option<ToolbarContainer> Sidebar { get; init; }

    public Guid Id(Guid container, int index)
        => Identity.IfNone(() => RuiFile.ItemId(container, "tool_bar_group_item", index));
}

public sealed record ToolbarContainer(CommandPresentation Presentation, IterableNE<ToolbarTab> Tabs) {
    public ToolbarPlacement Placement { get; init; } = new ToolbarPlacement.Docked(DockSide.Top);
    public bool Visible { get; init; } = true;
    public bool HidesSingleTab { get; init; }
    public Option<ToolbarDefinition> Selected { get; init; }

    public Guid Id(Guid file) => Uuid.NewNameBased(file, $"tool_bar_group/{Presentation.Name}");

    public Guid DockBarId(Guid file) => DockBarOf(Id(file));

    internal static Guid DockBarOf(Guid container) => Uuid.NewNameBased(container, "dock_bar");
}

public sealed record RuiFile {
    public Seq<ToolbarContainer> Containers { get; init; }
    public Seq<ToolbarDefinition> Toolbars { get; init; }
    public Seq<MenuExtension> Extensions { get; init; }
    public Seq<CommandItem<Macro>.Menu> Menus { get; init; }

    // --- [IDENTIFIERS]

    public static Guid ExtensionsId(Guid file) => Uuid.NewNameBased(file, "extend_rhino_menus");

    public static Guid MenuId(Guid file, CommandItem<Macro>.Menu menu) => Uuid.NewNameBased(file, $"menu/{menu.Presentation.Name}");

    public static Guid ItemId(Guid parent, string scope, int index) => Uuid.NewNameBased(parent, string.Create(CultureInfo.InvariantCulture, $"{scope}/{index}"));

    // --- [REGISTRATION]

    private sealed class ActiveFile(HostSession owner, FrozenDictionary<(Guid Menu, Guid Item), MenuEntry<Macro>.Item> items) {
        private readonly Atom<bool> _closed = Atom(value: false);

        internal Unit SetClosed(bool closed) => ignore(_closed.Swap(_ => closed));

        internal Unit Update(RuiUpdateUi ui)
            => !_closed.Value && items.TryGetValue((ui.MenuId, ui.MenuItemId), out MenuEntry<Macro>.Item? item)
                ? owner.Run(CommandMenu.ActiveDocument.Bind(item.Run.Read), item.Run.Presentation.Name).Match(
                    Succ: state => ignore((ui.Text = item.Run.Presentation.Text, ui.Enabled = state.Enabled, state.Marked.Iter(held => item.Mark.Apply(ui, held)))),
                    Fail: _ => ignore((ui.Enabled = false, item.Run.Marked.Iter(_ => item.Mark.Apply(ui, false)))))
                : ignore(ui.Enabled = false);
    }

    private static readonly System.Collections.Generic.HashSet<(Guid File, Guid Menu, Guid Item)> s_registered = [];
    private static readonly ConcurrentDictionary<Guid, ActiveFile> s_active = [];

    public IO<Unit> Register
        => unless(IO.lift(static () => RhinoApp.IsRunningHeadless), Scopes.Owned(
            from owner in IO.lift(static () => Session.Current)
            from file in IO.lift(owner.Product)
            let items = (Extensions.Filter(static extension => extension.Platforms.IsCurrent).Bind(extension => MenuEntry.Of(file, extension))
                        + Menus.Filter(static menu => menu.Presentation.Platforms.IsCurrent).Bind(menu => MenuEntry.Of(file, menu)))
                    .Bind(static entry => entry.Items)
                    .Filter(static item => item.Run.Enabled.IsSome || item.Run.Marked.IsSome)
                    .Strict()
            from unique in IO.lift(toSeq(items.GroupBy(static item => (item.Menu, item.Id))).Traverse(batch => {
                MenuEntry<Macro>.Item first = batch.First();
                return batch.Skip(1).All(first.Equals)
                    ? (Fin<MenuEntry<Macro>.Item>)first
                    : Fault.Of(RhinoReason.Repeated, (file, batch.Key.Menu, batch.Key.Id));
            }).As())
            let active = new ActiveFile(owner, unique.ToFrozenDictionary(static item => (item.Menu, item.Id)))
            from activated in Scopes.Acquired(
                IO.lift(() => Fault.Unless(s_active.TryAdd(file, active), RhinoReason.Taken, file)),
                _ => IO.lift(() => ignore(s_active.TryRemove(new System.Collections.Generic.KeyValuePair<Guid, ActiveFile>(file, active)))).OnMainThread)
            from registered in IO.lift(() => Calls.Each(unique, (item, index) =>
                Fault.Unless(Registered((file, item.Menu, item.Id)), RhinoReason.Declined, item.Id, index)))
            from synced in OpenToolbars.Changed.Choose(raised => Conversions.Present(raised.File == file, raised.Change)).Within(change => IO.lift(() => change switch {
                RuiFileChange.Opened => active.SetClosed(closed: false),
                RuiFileChange.Closed => active.SetClosed(closed: true),
                RuiFileChange.MacroAdded or RuiFileChange.MacroDeleted or RuiFileChange.MacroModified => unit,
            }))
            select unit).Map(unit)).As().OnMainThread.Scoped();

    private static bool Registered((Guid File, Guid Menu, Guid Item) key)
        => s_registered.Contains(key)
            || (RuiUpdateUi.RegisterMenuItem(key.File, key.Menu, key.Item, static (_, ui) =>
                ignore(s_active.TryGetValue(ui.FileId, out ActiveFile? file) ? file.Update(ui) : ignore(ui.Enabled = false)))
                && s_registered.Add(key));
}
