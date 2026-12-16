using System.Globalization;
using System.Reflection;
using System.Xml.Linq;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Styling;
using UUIDNext;

namespace Rasm.Rhino.Rui;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RuiTab(ToolbarTab Tab, HostPlatforms Scope, int Index, Option<(ToolbarContainer Container, HostPlatforms Scope)> Sidebar);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ToolbarElements {

    // --- [ITEMS]

    internal static Seq<HostPlatforms> Hosts { get; } = toSeq(HostPlatforms.Items).Filter(static platform => platform != HostPlatforms.All).Strict();

    internal static Option<(ToolbarDefinition Toolbar, FlyoutStyle Style)> Flyout(CommandItem<Macro> item)
        => item switch {
            CommandItem<Macro>.Choice choice => (new ToolbarDefinition(choice.Presentation with { Display = None }, [choice.Members.Map<CommandItem<Macro>>(static member => member)]), FlyoutStyle.Floating),
            CommandItem<Macro>.Menu menu => (new ToolbarDefinition(menu.Presentation with { Display = None }, menu.Groups), menu.Flyout),
            CommandItem<Macro>.Run or CommandItem<Macro>.Link => None,
        };

    internal static Option<CommandItem<Macro>.Run> Press(CommandItem<Macro> item, HostPlatforms scope)
        => item switch {
            CommandItem<Macro>.Run run => run,
            CommandItem<Macro>.Choice { Members: var members } => members.Find(run => run.Presentation.Platforms.Within(scope).IsSome),
            CommandItem<Macro>.Menu { Primary: var primary } => primary.Filter(run => run.Presentation.Platforms.Within(scope).IsSome),
            CommandItem<Macro>.Link { Primary: var primary } => primary.Filter(run => run.Presentation.Platforms.Within(scope).IsSome),
        };

    internal static Seq<XAttribute> Platforms(HostPlatforms platforms) => platforms == HostPlatforms.All ? [] : [new XAttribute("platforms", platforms.Key)];

    internal static Option<XAttribute> Bitmap(RuiDocument document, Option<IconResource> icon) => icon.Map(held => new XAttribute("bitmap_id", document.IconId(held)));

    // --- [CONTAINERS]

    private static readonly Guid s_sidebar = new(0x7491ffac, 0xebf2, 0x4214, 0xbf, 0x42, 0xd3, 0xd1, 0xe4, 0xe0, 0xf0, 0xe1);

    public static XElement Container(RuiDocument document, ToolbarContainer container, Seq<RuiTab> tabs, HashMap<Guid, Guid> copied)
        => new("tool_bar_group",
            new XAttribute("guid", container.Id(document.Id)),
            new XAttribute("dock_bar_guid64", container.DockBarId(document.Id)),
            new XAttribute("hide_single_tab", container.HidesSingleTab),
            container.Selected.Bind(selected => tabs.Find(held => string.Equals(held.Tab.Toolbar.Presentation.Name, selected.Presentation.Name, StringComparison.Ordinal)))
                .Map(held => new XAttribute("active_tool_bar_group", container.TabId(document.Id, held.Index))).ToSeq(),
            document.Text.Of("text", container.Presentation.Caption),
            new XElement("dock_bar_info",
                new XAttribute("visible", container.Visible),
                container.Placement switch {
                    ToolbarPlacement.Docked { Side: var side } => Seq(new XAttribute("dock_location", side.Key), new XAttribute("floating", value: false)),
                    ToolbarPlacement.Floating { Returns: var side, Bounds: var bounds } => Seq(new XAttribute("dock_location", side.Key), new XAttribute("floating", value: true))
                        + bounds.ToSeq().Bind(static held => Seq(
                            new XAttribute("float_point", string.Create(CultureInfo.InvariantCulture, $"{held.X},{held.Y}")),
                            new XAttribute("float_size", string.Create(CultureInfo.InvariantCulture, $"{held.Width},{held.Height}")))),
                }),
            from held in tabs
            let tab = container.TabId(document.Id, held.Index)
            select new XElement("tool_bar_group_item",
                new XAttribute("guid", tab),
                new XAttribute("as_menu", held.Tab.AsMenu),
                document.Text.Of("text", held.Tab.Toolbar.Presentation.Caption),
                held.Sidebar.Map(sidebar => new XElement("sidebar", new XAttribute("guid", s_sidebar), sidebar.Container.Id(document.Id))).ToSeq(),
                new XElement("tool_bar_id", copied.Find(tab).IfNone(() => document.ToolbarId(held.Tab.Toolbar, held.Scope)))));

    // --- [TOOLBARS]

    public static Fin<XElement> Toolbar(RuiDocument document, Guid id, ToolbarDefinition toolbar, HostPlatforms scope)
        => toolbar.Groups
            .Map(cluster => cluster.Choose(item => item.Presentation.Platforms.Within(scope).Map(platform => Some((Item: item, Platform: platform)))))
            .Filter(static cluster => !cluster.IsEmpty)
            .Intersperse(Seq(Option<(CommandItem<Macro> Item, HostPlatforms Platform)>.None))
            .Flatten()
            .Map((held, index) => (Held: held, Id: RuiFile.ItemId(id, "tool_bar_item", index)))
            .Traverse(item => item.Held
                .Map(held => Button(document, item.Id, held.Item, held.Platform, Routed(held.Item, held.Platform)))
                .IfNone(() => Seq(new XElement("tool_bar_item", new XAttribute("guid", item.Id), new XAttribute("button_style", "spacer")))))
            .As()
            .Map(items => new XElement("tool_bar",
                new XAttribute("guid", id),
                Bitmap(document, toolbar.Presentation.Icon || document.DefaultIcon).ToSeq(),
                Platforms(scope),
                toolbar.Presentation.Display.Map(static display => new XAttribute("item_display_style", display.Key)).ToSeq(),
                document.Text.Of("text", toolbar.Presentation.Caption),
                items));

    private static Seq<(HostPlatforms Platform, Option<CommandItem<Macro>.Run> Left, Option<CommandItem<Macro>.Run> Right)> Routed(CommandItem<Macro> item, HostPlatforms scope)
        => (from platform in scope == HostPlatforms.All ? Hosts : Seq(scope)
            let left = Press(item, platform)
            let right = left.Bind(static run => run.Alternate).Filter(run => run.Presentation.Platforms.Within(platform).IsSome)
            select (Platform: platform, Left: left, Right: right)).Strict() switch {
                [var first, var second] when first.Left == second.Left && first.Right == second.Right => [first with { Platform = scope }],
                var separate => separate,
            };

    private static Fin<Seq<XElement>> Button(
        RuiDocument document, Guid id, CommandItem<Macro> item, HostPlatforms scope,
        Seq<(HostPlatforms Platform, Option<CommandItem<Macro>.Run> Left, Option<CommandItem<Macro>.Run> Right)> routes)
        => Fault.Unless(
                Spared(item.Enabled) && routes.ForAll(static route => (route.Left.ToSeq() + route.Right.ToSeq()).ForAll(static run => Spared(run.Enabled) && Spared(run.Marked))),
                RuiReason.Unsupported,
                item.Presentation.Name)
            .Map(_ => Linked(document, item, scope))
            .Bind(linked => routes.Traverse(route => (
                    document.MacroId(route.Left.Map(static run => run.Action), item.Presentation),
                    route.Right.Traverse(run => document.MacroId(Some(run.Action), run.Presentation)).As())
                .Apply((left, right) => new XElement("tool_bar_item",
                    new XAttribute("guid", routes.Count is 1 ? id : Uuid.NewNameBased(id, route.Platform.Key)),
                    linked.Bind(static held => held.Style.ButtonStyle).Map(static style => new XAttribute("button_style", style)).ToSeq(),
                    item.Presentation.Shown.ToSeq().Bind(static display => Seq(new XAttribute("button_display_mode", display.Key), new XAttribute("display_style_from_parent", bool.FalseString))),
                    Platforms(route.Platform),
                    document.Text.Of("text", item.Presentation.Caption),
                    new XElement("left_macro_id", left),
                    right.Map(static held => new XElement("right_macro_id", held)).ToSeq(),
                    linked.Map(static held => held.Link).ToSeq())).As()).As());

    private static Option<(FlyoutStyle Style, XElement Link)> Linked(RuiDocument document, CommandItem<Macro> item, HostPlatforms scope)
        => item switch {
            CommandItem<Macro>.Link link => (link.Flyout, new XElement("link", new XAttribute("style", link.Flyout.LinkStyle), new XAttribute("source_file_guid", link.File), link.Toolbar)),
            CommandItem<Macro>.Run or CommandItem<Macro>.Choice or CommandItem<Macro>.Menu
                => Flyout(item).Map(flyout => (flyout.Style, new XElement("link", new XAttribute("style", flyout.Style.LinkStyle), document.ToolbarId(flyout.Toolbar, scope)))),
        };

    private static bool Spared(Option<ItemRule> rule) => rule.ForAll(static held => held.Menus);

    // --- [ICONS]

    public static Fin<XElement> Icon(RuiDocument document, IconResource icon)
        => icon switch {
            IconResource.Embedded { Assembly: var assembly, Id: var id } => Svg(assembly, Seq(Variant(id, document.Target.ResourceSuffix), id)).ToFin(Fault.Of(RuiReason.Missing, id)).Map(light =>
                new XElement("icon",
                    new XAttribute("guid", document.IconId(icon)),
                    new XAttribute("name", id),
                    new XElement("light", light.Drawing),
                    Svg(assembly, Seq(light.Key, id).Map(static key => Variant(key, "_darkmode"))).Map(static dark => new XElement("dark", dark.Drawing)).ToSeq())),
            IconResource.Host { Id: var id } => new XElement("icon", new XAttribute("guid", document.IconId(icon)), new XAttribute("resource", id)),
        };

    private static string Variant(string id, string suffix) => Path.GetFileNameWithoutExtension(id) + suffix + Path.GetExtension(id);

    private static Option<(string Key, XElement Drawing)> Svg(Assembly assembly, Seq<string> keys)
        => keys.Choose(key => Read(assembly, key).Map(drawing => (Key: key, Drawing: drawing))).Head;

    private static Option<XElement> Read(Assembly assembly, string key) {
        using Stream? stream = assembly.GetManifestResourceStream(key);
        return Optional(stream).Map(static held => XElement.Load(held));
    }
}
