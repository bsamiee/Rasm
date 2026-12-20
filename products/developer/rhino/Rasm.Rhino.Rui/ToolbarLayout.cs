using System.Globalization;
using System.Xml.Linq;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Toolbars;
using Rhino;
using SuperLinq;
using UUIDNext;

namespace Rasm.Rhino.Rui;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RuiTab(Guid Id, ToolbarTab Tab, ToolbarLayout Layout, Option<(ToolbarContainer Container, HostPlatforms Scope)> Sidebar);

internal sealed class ToolbarLayout(Guid id, ToolbarDefinition toolbar, HostPlatforms scope) {
    private sealed record Link(FlyoutStyle Style, Guid Toolbar, Option<Guid> File = default) {
        internal XElement Element => new("link", new XAttribute("style", Style.LinkStyle), File.Map(static id => new XAttribute("source_file_guid", id)).ToSeq(), Toolbar);
    }

    private sealed record Clicks(Option<CommandItem<Macro>.Run> Left, Option<CommandItem<Macro>.Run> Right, Option<Link> Link);

    private sealed record Slot(int Group, string Seed, CommandItem<Macro> Item, Option<ToolbarLayout> Child, Seq<(HostPlatforms Scope, Clicks Presses)> Routes);

    private readonly Seq<Slot> _slots = toSeq(toolbar.Groups.Index().SelectMany(static cluster => cluster.Item.Select(item => (Group: cluster.Index, Item: item)))
            .IndexBy(static row => row.Item.Presentation.Name, StringComparer.Ordinal))
        .Choose(row => row.item.Item.Presentation.Platforms.Within(scope).Map(allowed => Place(id, row.item.Group, row.item.Item, row.index, allowed)))
        .Filter(static slot => !slot.Routes.IsEmpty).Strict();

    internal Guid Id { get; } = id;
    internal HostPlatforms Scope { get; } = scope;
    internal bool Visible => !_slots.IsEmpty;
    internal Seq<ToolbarLayout> Reachable => toSeq(SuperEnumerable.TraverseDepthFirst(this, static row => row._slots.Choose(static slot => slot.Child)));

    // --- [ROUTES]

    private static Slot Place(Guid owner, int group, CommandItem<Macro> item, int occurrence, HostPlatforms scope) {
        CommandPresentation presentation = item.Presentation;
        string seed = string.Create(CultureInfo.InvariantCulture, $"tool_bar_item/{presentation.Name.Length}/{presentation.Name}/{occurrence}");
        (Option<ToolbarLayout> child, Option<Link> target) = item switch {
            CommandItem<Macro>.Choice choice => Flyout(choice.Flyout, [choice.Members.Map<CommandItem<Macro>>(static member => member)]),
            CommandItem<Macro>.Menu menu => Flyout(menu.Flyout, menu.Groups),
            CommandItem<Macro>.Link external => (None, Some(new Link(external.Flyout, external.Toolbar, external.File))),
            CommandItem<Macro>.Run => (None, None),
        };
        return new(group, seed, item, child, toSeq(
            from platform in (scope == HostPlatforms.All ? RuiElement.Hosts : Seq(scope)).AsEnumerable()
            let presses = item.DirectPresses(platform)
            let link = target.Filter(_ => child.ForAll(bar => bar._slots.Exists(slot => slot.Routes.Exists(row => row.Scope.Within(platform).IsSome))))
            where link.IsSome || presses.Primary.IsSome || presses.Alternate.IsSome
            group platform by new Clicks(presses.Primary, presses.Alternate, link) into route
            select (RuiElement.Coverage(route), route.Key)).Strict());

        (Option<ToolbarLayout>, Option<Link>) Flyout(FlyoutStyle style, Seq<Seq<CommandItem<Macro>>> groups) {
            ToolbarLayout bar = new(Uuid.NewNameBased(Uuid.NewNameBased(owner, seed), "link"), new ToolbarDefinition(presentation with { Display = None }, groups), scope);
            return bar.Visible ? (Some(bar), Some(new Link(style, bar.Id))) : (None, None);
        }
    }

    // --- [CONTAINERS]

    private static readonly Guid s_sidebar = new(0x7491ffac, 0xebf2, 0x4214, 0xbf, 0x42, 0xd3, 0xd1, 0xe4, 0xe0, 0xf0, 0xe1);

    public static XElement Container(RuiDocument document, ToolbarContainer container, Seq<RuiTab> tabs, HashMap<Guid, Guid> copied)
        => RuiElement.Node("tool_bar_group", container.Id(document.Id),
            new XAttribute("dock_bar_guid64", container.DockBarId(document.Id)),
            new XAttribute("hide_single_tab", container.HidesSingleTab),
            container.Placement is ToolbarPlacement.Floating { Bounds: var bounds }
                ? bounds.Map(static frame => new XAttribute("point_floating", Position(frame))).ToSeq() : Seq<XAttribute>(),
            container.Selected.Bind(selected => tabs.Find(held => string.Equals(held.Tab.Toolbar.Presentation.Name, selected.Presentation.Name, StringComparison.Ordinal)))
                .Map(held => new XAttribute("active_tool_bar_group", held.Id)).ToSeq(),
            document.Text("text", container.Presentation.Caption),
            new XElement("dock_bar_info",
                new XAttribute("visible", container.Visible),
                container.Placement switch {
                    ToolbarPlacement.Docked { Side: var side } => Seq(new XAttribute("dock_location", side.Key), new XAttribute("floating", value: false)),
                    ToolbarPlacement.Floating { Returns: var side, Bounds: var initial } => Seq(new XAttribute("dock_location", side.Key), new XAttribute("floating", value: true))
                        + initial.ToSeq().Bind(static held => Seq(
                            new XAttribute("float_point", Position(held)),
                            new XAttribute("float_size", string.Create(CultureInfo.InvariantCulture, $"{held.Width},{held.Height}")))),
                }),
            from held in tabs
            select RuiElement.Node("tool_bar_group_item", held.Id,
                new XAttribute("as_menu", held.Tab.AsMenu),
                document.Text("text", held.Tab.Toolbar.Presentation.Caption),
                held.Sidebar.Map(sidebar => new XElement("sidebar", new XAttribute("guid", s_sidebar), sidebar.Container.Id(document.Id))).ToSeq(),
                new XElement("tool_bar_id", copied.Find(held.Id).IfNone(held.Layout.Id))));

    private static string Position(System.Drawing.Rectangle frame) => string.Create(CultureInfo.InvariantCulture, $"{frame.X},{frame.Y}");

    // --- [TOOLBARS]

    internal Fin<RuiElement> Write(RuiDocument document, Guid id) {
        Guid ButtonId(string seed, HostPlatforms scope) {
            Guid button = Uuid.NewNameBased(id, seed);
            return scope == Scope ? button : Uuid.NewNameBased(button, scope.Key);
        }

        return from groups in toSeq(_slots.GroupBy(static slot => slot.Group))
               .Traverse(section => toSeq(section).Bind(slot => slot.Routes.Map(route => (Slot: slot, route.Scope, route.Presses)))
                   .Traverse(row => Button(document, ButtonId(row.Slot.Seed, row.Scope), row.Slot.Item, row.Presses, row.Scope)).As()
                   .Map(buttons => (Gap: RuiFile.ItemId(id, "separator", section.Key), Rows: buttons))).As()
               let rows = RuiElement.Separated(groups, static (gap, scope) => RuiElement.Node("tool_bar_item", gap, new XAttribute("button_style", "spacer"), RuiElement.Platforms(scope)))
               let icon = toolbar.Presentation.Icon || document.DefaultIcon
               select new RuiElement(RuiElement.Node("tool_bar", id,
                   document.Bitmap(icon),
                   RuiElement.Platforms(Scope),
                   toolbar.Presentation.Display.Map(static display => new XAttribute("item_display_style", display.Key)).ToSeq(),
                   document.Text("text", toolbar.Presentation.Caption),
                   rows.Map(static row => row.Element)), Scope, rows.Bind(static row => row.Scripts), icon);
    }

    private static Fin<RuiElement> Button(RuiDocument document, Guid id, CommandItem<Macro> item, Clicks clicks, HostPlatforms scope)
        => from identified in Fault.Unless(item is not CommandItem<Macro>.Link link || (link.File != Guid.Empty && link.Toolbar != Guid.Empty),
               RhinoReason.Invalid, item.Presentation.Name)
           from accepted in Fault.Unless(Spared(item.Enabled)
               && (clicks.Left.ToSeq() + clicks.Right.ToSeq()).ForAll(static run => Spared(run.Enabled) && Spared(run.Marked)),
               RuiReason.Unsupported, item.Presentation.Name)
           let visual = item.Presentation with {
               Help = item.Presentation.Help || clicks.Left.Bind(static run => run.Presentation.Help),
               Icon = item.Presentation.Icon || clicks.Left.Bind(static run => run.Presentation.Icon) || clicks.Right.Bind(static run => run.Presentation.Icon),
               Display = item.Presentation.Display || clicks.Left.Bind(static run => run.Presentation.Display),
           }
           from left in document.Script(clicks.Left.Map(static run => run.Action), visual)
           from right in clicks.Right.Traverse(run => document.Script(Some(run.Action), run.Presentation)).As()
           select new RuiElement(RuiElement.Node("tool_bar_item", id,
                 clicks.Link.Bind(static held => held.Style.ButtonStyle).Map(static style => new XAttribute("button_style", style)).ToSeq(),
                 visual.Shown.ToSeq().Bind(static display
                     => Seq(new XAttribute("button_display_mode", display.Key), new XAttribute("display_style_from_parent", bool.FalseString))),
                 RuiElement.Platforms(scope),
                 document.Text("text", visual.Caption),
                 document.Text("button_text", visual.Caption),
                 new XElement("left_macro_id", left.Id),
                 right.Map(static held => new XElement("right_macro_id", held.Id)).ToSeq(),
                 clicks.Link.Map(static held => held.Element).ToSeq()),
               scope, left.Cons(right.ToSeq()));

    private static bool Spared(Option<Condition<Option<RhinoDoc>>> rule) => rule.ForAll(static held => held.Menus);
}
