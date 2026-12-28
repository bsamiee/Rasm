using System.Collections.Concurrent;
using System.ComponentModel;
using System.Globalization;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.UI;
using SuperLinq;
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

public sealed record ToolbarDefinition(CommandPresentation Presentation, Seq<Seq<CommandItem<Macro>>> Groups) {
    [Description("Identity of its tab in a container. Without one it follows the tab's place")]
    public Option<Guid> Tab { get; init; }

    public bool AsMenu { get; init; }
    public Option<ToolbarContainer> Sidebar { get; init; }

    public Guid Id(Guid file) => Uuid.NewNameBased(file, $"tool_bar/{Presentation.Name}");

    public Guid TabId(Guid container, int index) => Tab.IfNone(() => RuiFile.ItemId(container, "tool_bar_group_item", index));
}

public sealed record ToolbarContainer(CommandPresentation Presentation, IterableNE<ToolbarDefinition> Tabs) {
    public DockSide Side { get; init; } = DockSide.Top;
    public bool Floating { get; init; }
    public Option<System.Drawing.Rectangle> FloatingBounds { get; init; }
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
    public Seq<CommandItem<Macro>> Menus { get; init; }

    // --- [IDENTIFIERS]

    public static Guid ExtensionsId(Guid file) => Uuid.NewNameBased(file, "extend_rhino_menus");

    public static Guid MenuId(Guid file, CommandItem<Macro> menu) => Uuid.NewNameBased(file, $"menu/{menu.Presentation.Name}");

    public static Guid ItemId(Guid parent, string scope, int index) => Uuid.NewNameBased(parent, string.Create(CultureInfo.InvariantCulture, $"{scope}/{index}"));

    // --- [REGISTRATION]

    private sealed class ActiveFile(HostSession owner, FrozenDictionary<(Guid Menu, Guid Item), (CommandItem<Macro> Item, bool Exclusive)> items) {
        private readonly Atom<bool> _closed = Atom(value: false);

        internal Unit SetClosed(bool closed) => ignore(_closed.Swap(_ => closed));

        internal Unit Update(RuiUpdateUi ui)
            => !_closed.Value && items.TryGetValue((ui.MenuId, ui.MenuItemId), out (CommandItem<Macro> Item, bool Exclusive) held)
                ? owner.Run(CommandMenu.ActiveDocument.Bind(held.Item.Read), held.Item.Presentation.Name).Match(
                    Succ: state => ignore((ui.Text = held.Item.Presentation.Text, ui.Enabled = state.Enabled, state.Marked.Iter(marked => Mark(ui, held.Exclusive, marked)))),
                    Fail: _ => ignore((ui.Enabled = false, held.Item.Marked.Iter(_ => Mark(ui, held.Exclusive, marked: false)))))
                : ignore(ui.Enabled = false);

        private static Unit Mark(RuiUpdateUi ui, bool exclusive, bool marked) => ignore(exclusive ? (ui.RadioChecked = marked) : (ui.Checked = marked));
    }

    private static readonly System.Collections.Generic.HashSet<(Guid File, Guid Menu, Guid Item)> s_registered = [];
    private static readonly ConcurrentDictionary<Guid, ActiveFile> s_active = [];

    public IO<Unit> Register
        => unless(IO.lift(static () => RhinoApp.IsRunningHeadless), Scopes.Owned(
            from owner in IO.lift(static () => Session.Current)
            from file in IO.lift(owner.Product)
            let entries = Extensions.Filter(static extension => extension.Platforms.IsCurrent).Bind(extension => MenuEntry.Of(file, extension))
                + Menus.Filter(static menu => menu.Presentation.Platforms.IsCurrent).Bind(menu => MenuEntry.Of(file, menu))
            let updated = toSeq(SuperEnumerable.TraverseDepthFirst(new MenuEntry<Macro>(file, file, None, entries), static entry => entry.Children))
                .Choose(static entry => entry.Item.Filter(item => entry.Children.IsEmpty && item.Presentation.Platforms.IsCurrent && (item.Enabled.IsSome || item.Marked.IsSome))
                    .Map(item => (Key: (entry.Menu, entry.Id), Held: (Item: item, entry.Exclusive)))).Distinct().Strict()
            from unique in IO.lift(Conversions.Unique(updated, static entry => entry.Key))
            let active = new ActiveFile(owner, unique.ToFrozenDictionary(static entry => entry.Key, static entry => entry.Held))
            from activated in Scopes.Acquired(
                IO.lift(() => Fault.Unless(s_active.TryAdd(file, active), RhinoReason.Taken, file)),
                _ => IO.lift(() => ignore(s_active.TryRemove(new System.Collections.Generic.KeyValuePair<Guid, ActiveFile>(file, active)))).OnMainThread)
            from registered in IO.lift(() => Calls.Each(unique, (item, index) =>
                Fault.Unless(Registered((file, item.Key.Menu, item.Key.Id)), RhinoReason.Declined, item.Key.Id, index)))
            from synced in (ApplicationEvents.ToolbarFilesChanged.Choose(raised => Conversions.Present(raised.File == file, raised.Change)) | HostEvent.Empty<RuiFileChange>()).Within(change => IO.lift(() => change switch {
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
