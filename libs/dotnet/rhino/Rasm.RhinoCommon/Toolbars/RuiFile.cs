using System.Globalization;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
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
    public static readonly FlyoutStyle Floating = new(nameof(Floating), None, "floattotop");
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
    public bool AsMenu { get; init; }
    public Option<ToolbarContainer> Sidebar { get; init; }
}

public sealed record ToolbarContainer(Presentation Presentation, IterableNE<ToolbarTab> Tabs) {
    public ToolbarPlacement Placement { get; init; } = new ToolbarPlacement.Docked(DockSide.Top);
    public bool Visible { get; init; } = true;
    public bool HidesSingleTab { get; init; }
    public Option<ToolbarDefinition> Selected { get; init; }

    public Guid Id(Guid file) => Uuid.NewNameBased(file, $"tool_bar_group/{Presentation.Name}");

    public Guid DockBarId(Guid file) => DockBarOf(Id(file));

    internal static Guid DockBarOf(Guid container) => Uuid.NewNameBased(container, "dock_bar");

    public Guid TabId(Guid file, int index) => RuiFile.ItemId(Id(file), "tool_bar_group_item", index);
}

public sealed record RuiFile {

    // --- [CONTENTS]

    public Seq<ToolbarContainer> Containers { get; init; }
    public Seq<ToolbarDefinition> Toolbars { get; init; }
    public Seq<MenuExtension> Extensions { get; init; }
    public Seq<CommandItem<Macro>.Menu> Menus { get; init; }

    // --- [IDENTIFIERS]

    internal static Fin<Guid> Identity => Session.Assembly.Bind(static assembly => Conversions.Identified(assembly));

    public static Guid ExtensionsId(Guid file) => Uuid.NewNameBased(file, "extend_rhino_menus");

    public static Guid MenuId(Guid file, CommandItem<Macro>.Menu menu) => Uuid.NewNameBased(file, $"menu/{menu.Presentation.Name}");

    public static Guid ItemId(Guid parent, string scope, int index) => Uuid.NewNameBased(parent, string.Create(CultureInfo.InvariantCulture, $"{scope}/{index}"));

    // --- [REGISTRATION]

    public IO<Unit> Register
        => (from headless in IO.lift(static () => RhinoApp.IsRunningHeadless)
            from registered in unless(headless, Registered()).As()
            select unit).OnMainThread.Scoped();

    private IO<Unit> Registered()
        => (from file in IO.lift(static () => Identity)
            let items = (Extensions.Filter(static extension => extension.Platforms.IsCurrent).Bind(extension => MenuEntry.Of(file, extension))
                        + Menus.Filter(static menu => menu.Presentation.Platforms.IsCurrent).Bind(menu => MenuEntry.Of(file, menu)))
                    .Bind(static entry => entry.Items)
                    .Filter(static item => item.Run.Enabled.IsSome || item.Run.Marked.IsSome)
                    .Strict()
            from unique in IO.lift(Conversions.Unique(items, static item => item.Id))
            from live in use(() => toAtomHashMap(unique.Map(static item => (item.Id, item))), static held => held.Clear())
            let update = new RuiUpdateUi.UpdateMenuItemEventHandler((_, ui) => ignore(Session.Run(
                live.Find(ui.MenuItemId).Traverse(item => Updated(item, ui)).As())))
            from registered in IO.lift(() => Calls.Each(unique, (item, index) =>
                Fault.Unless(RuiUpdateUi.RegisterMenuItem(file, item.Menu, item.Id, update), RhinoReason.Declined, item.Id, index)))
            select unit).BracketFail();

    private static IO<Unit> Updated(MenuEntry<Macro>.Item item, RuiUpdateUi ui)
        => from doc in IO.lift(static () => Optional(RhinoDoc.ActiveDoc))
           from state in item.Run.Read(doc)
           from shown in IO.lift(() => {
               (ui.Enabled, ui.Text) = (state.Enabled, item.Run.Presentation.Text);
               state.Marked.Iter(held => item.Mark.Apply(ui, held));
           })
           select unit;

    // --- [PLACEMENT]

    public IO<Unit> Place(Func<ToolbarContainer, bool> visible, IO<Unit> placed)
        => from file in IO.lift(static () => Identity)
           let rows = Containers.Filter(static container => container.Presentation.Platforms.IsCurrent
                   && toSeq(container.Tabs).Exists(static tab => tab.Toolbar.Presentation.Platforms.IsCurrent))
               .Map(container => (Id: container.Id(file), Visible: visible(container))).Strict()
           from queued in rows.IsEmpty ? placed : Awaited(file, rows, placed)
           select unit;

    private static IO<Unit> Awaited(Guid file, Seq<(Guid Id, bool Visible)> rows, IO<Unit> placed)
        => (from pending in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
            let apply = pending.ValueIO.Bind(alive => when(alive.IsSome,
                Applied(file, rows, placed).Bind(arranged => when(arranged, Scopes.Clear(pending)).As())).As())
            from attached in Scopes.Replace(pending,
                when(Native.Available, RuiFileEvent.Events.Of<RuiFileEvent.Opened>()
                    .Choose(raised => Conversions.Present(raised.File == file, unit))
                    .Within(_ => MainLoop.Post(apply))).As())
            from queued in MainLoop.Post(apply)
            select unit).Scoped();

    private static IO<bool> Applied(Guid file, Seq<(Guid Id, bool Visible)> rows, IO<Unit> placed)
        => (from groups in IO.lift(() => OpenToolbars.Files.Find(open => open.Id == file)
                    .ToSeq().Bind(OpenToolbars.Groups).ToFrozenDictionary(static group => group.Id))
            let found = rows.Traverse(row => groups.TryGetValue(row.Id, out ToolbarGroup? group)
                ? Some((Group: group, row.Visible)) : None).As()
            from arranged in found.Match(
                Some: held => Placed(held, placed),
                None: () => Native.Available ? IO.pure(false) : IO.fail<bool>(Fault.Of(RhinoReason.Missing, (file, rows.Map(static row => row.Id)))))
            select arranged).OnMainThread;

    private static IO<bool> Placed(Seq<(ToolbarGroup Group, bool Visible)> groups, IO<Unit> placed)
        => Preference.Swap(groups.Map(static row => Visibility(row.Group, row.Visible)))
            .Bind(restore => placed.Map(true)
                | @catch(error => restore.MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<bool>(error)));

    private static IO<IO<Unit>> Visibility(ToolbarGroup group, bool shown)
        => IO.lift(() => group.Visible).Bind(visible => visible == shown ? IO.pure(unitIO)
            : Preference.Exchange(OpenToolbars.Show(group, shown), OpenToolbars.Show(group, visible)));
}
