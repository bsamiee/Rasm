using System.Globalization;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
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
    internal const string DockBar = "dock_bar";

    public ToolbarPlacement Placement { get; init; } = new ToolbarPlacement.Docked(DockSide.Top);
    public bool Visible { get; init; } = true;
    public bool HidesSingleTab { get; init; }
    public Option<ToolbarDefinition> Selected { get; init; }

    public Guid Id(Guid file) => Uuid.NewNameBased(file, $"tool_bar_group/{Presentation.Name}");

    public Guid DockBarId(Guid file) => Uuid.NewNameBased(Id(file), DockBar);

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
        => unless(IO.lift(static () => RhinoApp.IsRunningHeadless),
                from file in IO.lift(static () => Identity)
                let items = (Extensions.Filter(static extension => extension.Platforms.IsCurrent).Bind(extension => MenuEntry.Of(file, extension))
                        + Menus.Filter(static menu => menu.Presentation.Platforms.IsCurrent).Bind(menu => MenuEntry.Of(file, menu)))
                    .Bind(static entry => entry.Items)
                    .Filter(static item => item.Run.Enabled.IsSome || item.Run.Marked.IsSome)
                    .Strict()
                from live in use(() => toAtomHashMap(items.Map(static item => (item.Id, item))), static held => held.Clear())
                let handler = Updated(live)
                from registered in IO.lift(() => Products.Each(items, (item, index) =>
                    Fault.Unless(RuiUpdateUi.RegisterMenuItem(file, item.Menu, item.Id, handler), RhinoReason.Declined, item.Id, index)))
                select unit)
            .As()
            .Scoped();

    private static RuiUpdateUi.UpdateMenuItemEventHandler Updated(AtomHashMap<Guid, MenuEntry<Macro>.Item> live)
        => (_, ui) => ignore(Session.Run(live.Find(ui.MenuItemId).Traverse(item =>
            from doc in IO.lift(static () => Optional(RhinoDoc.ActiveDoc))
            from enabled in item.Run.Enabled.Map(rule => rule.Holds(doc)).IfNone(IO.pure(value: true))
            from marked in item.Run.Marked.Traverse(rule => rule.Holds(doc)).As()
            from shown in IO.lift(() => (ui.Enabled, ui.Text) = (enabled, item.Run.Presentation.Text))
            from mark in IO.lift(() => marked.Iter(held => item.Mark.Apply(ui, held)))
            select unit).As()));

    // --- [PLACEMENT]

    public IO<Unit> Place(Func<ToolbarContainer, bool> visible, IO<Unit> placed)
        => from file in IO.lift(static () => Identity)
           let rows = Containers
               .Filter(static container => container.Presentation.Platforms.IsCurrent && toSeq(container.Tabs).Exists(static tab => tab.Toolbar.Presentation.Platforms.IsCurrent))
               .Map(container => (Id: container.Id(file), Visible: visible(container)))
               .Strict()
           from queued in iff(rows.IsEmpty, placed,
               (from done in IO.lift(static () => Atom(value: false))
                from post in MainLoop.Mailbox<Guid, Unit>(_ => Placed(file, rows, done, placed))
                from attached in when(OperatingSystem.IsMacOS(), RuiFileEvent.Events.Of<RuiFileEvent.Opened>()
                    .Choose(raised => Conversions.Present(raised.File == file, unit))
                    .Within(_ => post(file, unit))).As()
                from requested in post(file, unit)
                select unit).Scoped()).As()
           select unit;

    private static IO<Unit> Placed(Guid file, Seq<(Guid Id, bool Visible)> rows, Atom<bool> done, IO<Unit> placed)
        => done.ValueIO.Bind(finished => unless(finished,
            from found in IO.lift(() => Conversions.Rows(RhinoApp.ToolbarFiles).Find(open => open.Id == file).Traverse(static open => OpenToolbarFile.Of(open)).As())
            from containers in found.Map(static open => open.Containers).IfNone(IO.pure(Seq<OpenContainer>()))
            let matched = rows.Traverse(row => containers.Find(container => container.Id == row.Id).Map(container => (Container: container, row.Visible))).As()
            from took in matched.Traverse(static K<IO, Seq<bool>> (pairs) => pairs.MapM(static IO<bool> (row) =>
                row.Container.Visible.Write(row.Visible).Bind(IO<bool> (_) => row.Container.Visible.Read).Map(held => held == row.Visible))).As()
            from recorded in when(took.Exists(static all => all.ForAll(static held => held)), placed.Bind(_ => done.SwapIO(static _ => true)).Map(static _ => unit)).As()
            select unit).As());
}
