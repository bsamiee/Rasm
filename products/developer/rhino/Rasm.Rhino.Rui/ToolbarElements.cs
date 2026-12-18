using System.Globalization;
using System.Reflection;
using System.Xml.Linq;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using UUIDNext;

namespace Rasm.Rhino.Rui;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RuiTab(Guid Id, ToolbarTab Tab, HostPlatforms Scope, Option<(ToolbarContainer Container, HostPlatforms Scope)> Sidebar);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ToolbarElements {

    // --- [ITEMS]

    internal static Seq<HostPlatforms> Hosts { get; } = toSeq(HostPlatforms.Items).Filter(static platform => platform != HostPlatforms.All).Strict();

    internal static Option<ToolbarDefinition> Flyout(CommandItem<Macro> item)
        => item switch {
            CommandItem<Macro>.Choice choice => new ToolbarDefinition(choice.Presentation with { Display = None },
                [choice.Members.Map<CommandItem<Macro>>(static member => member)]),
            CommandItem<Macro>.Menu menu => new ToolbarDefinition(menu.Presentation with { Display = None }, menu.Groups),
            CommandItem<Macro>.Run or CommandItem<Macro>.Link => None,
        };

    internal static Seq<(int Group, int Index, string Name, int Occurrence, CommandItem<Macro> Item)> Slots(ToolbarDefinition toolbar)
        => toSeq(
            from cluster in toolbar.Groups.Index()
            from item in cluster.Item.Index()
            group (Group: cluster.Index, Index: item.Index, Item: item.Item) by item.Item.Presentation.Name into named
            from row in named.Index()
            select (row.Item.Group, row.Item.Index, named.Key, row.Index, row.Item.Item));

    internal static Guid ButtonId(Guid toolbar, string name, int occurrence)
        => Uuid.NewNameBased(toolbar, string.Create(CultureInfo.InvariantCulture, $"tool_bar_item/{name.Length}/{name}/{occurrence}"));

    internal static Guid FlyoutId(Guid toolbar, string name, int occurrence)
        => Uuid.NewNameBased(ButtonId(toolbar, name, occurrence), "link");

    internal static bool Reachable(ToolbarDefinition toolbar, HostPlatforms scope)
        => (scope == HostPlatforms.All ? Hosts : Seq(scope)).Exists(platform =>
            toolbar.Groups.Flatten().Exists(item => Route(item, platform).IsSome));

    private static Option<Clicks> Route(CommandItem<Macro> item, HostPlatforms platform)
        => from scope in item.Presentation.Platforms.Within(platform)
           let left = item switch {
               CommandItem<Macro>.Run run => Some(run),
               CommandItem<Macro>.Choice choice => choice.Members.Find(run => run.Presentation.Platforms.Within(scope).IsSome),
               CommandItem<Macro>.Menu menu => menu.Primary,
               CommandItem<Macro>.Link link => link.Primary,
           }
           let primary = left.Filter(run => run.Presentation.Platforms.Within(scope).IsSome)
           let explicitAlternate = item switch {
               CommandItem<Macro>.Menu menu => menu.Alternate,
               CommandItem<Macro>.Link link => link.Alternate,
               CommandItem<Macro>.Run or CommandItem<Macro>.Choice => Option<CommandItem<Macro>.Run>.None,
           }
           let alternate = explicitAlternate.Filter(run => run.Presentation.Platforms.Within(scope).IsSome)
               | primary.Bind(static run => run.Alternate).Filter(run => run.Presentation.Platforms.Within(scope).IsSome)
           let linked = item is CommandItem<Macro>.Link
               || Flyout(item).Exists(flyout => flyout.Groups.Flatten().Exists(member => Route(member, scope).IsSome))
           where linked || primary.IsSome || alternate.IsSome
           select new Clicks(primary, alternate, linked);

    internal static Seq<XAttribute> Platforms(HostPlatforms platforms) => platforms == HostPlatforms.All ? [] : [new XAttribute("platforms", platforms.Key)];

    internal static Option<XAttribute> Bitmap(RuiDocument document, Option<IconResource> icon) => icon.Map(held => new XAttribute("bitmap_id", document.IconId(held)));

    // --- [CONTAINERS]

    private static readonly Guid s_sidebar = new(0x7491ffac, 0xebf2, 0x4214, 0xbf, 0x42, 0xd3, 0xd1, 0xe4, 0xe0, 0xf0, 0xe1);

    public static XElement Container(RuiDocument document, ToolbarContainer container, Seq<RuiTab> tabs, HashMap<Guid, Guid> copied)
        => new("tool_bar_group",
            new XAttribute("guid", container.Id(document.Id)),
            new XAttribute("dock_bar_guid64", container.DockBarId(document.Id)),
            new XAttribute("hide_single_tab", container.HidesSingleTab),
            container.Placement is ToolbarPlacement.Floating { Bounds: var bounds }
                ? bounds.Map(static frame => new XAttribute("point_floating", Position(frame))).ToSeq() : Seq<XAttribute>(),
            container.Selected.Bind(selected => tabs.Find(held => string.Equals(held.Tab.Toolbar.Presentation.Name, selected.Presentation.Name, StringComparison.Ordinal)))
                .Map(held => new XAttribute("active_tool_bar_group", held.Id)).ToSeq(),
            document.Text.Of("text", container.Presentation.Caption),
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
            select new XElement("tool_bar_group_item",
                new XAttribute("guid", held.Id),
                new XAttribute("as_menu", held.Tab.AsMenu),
                document.Text.Of("text", held.Tab.Toolbar.Presentation.Caption),
                held.Sidebar.Map(sidebar => new XElement("sidebar", new XAttribute("guid", s_sidebar), sidebar.Container.Id(document.Id))).ToSeq(),
                new XElement("tool_bar_id", copied.Find(held.Id).IfNone(() => document.ToolbarId(held.Tab.Toolbar, held.Scope)))));

    private static string Position(System.Drawing.Rectangle frame) => string.Create(CultureInfo.InvariantCulture, $"{frame.X},{frame.Y}");

    // --- [TOOLBARS]

    private sealed record Clicks(Option<CommandItem<Macro>.Run> Left, Option<CommandItem<Macro>.Run> Right, bool Linked);

    private sealed record Placement(int Group, int Index, Guid Id, Option<(CommandItem<Macro> Item, Clicks Route, Guid Flyout)> Activation) {
        public static Placement Spacer(Guid toolbar, int group) => new(group, -1, RuiFile.ItemId(toolbar, "separator", group), None);
    }

    public static Fin<RuiElement> Toolbar(RuiDocument document, Guid id, Guid owner, ToolbarDefinition toolbar, HostPlatforms scope) {
        Seq<HostPlatforms> hosts = scope == HostPlatforms.All ? Hosts : Seq(scope);
        var slots = Slots(toolbar).Strict();
        var layout =
            from platform in hosts.AsEnumerable()
            from cluster in slots
                .Choose(slot => Route(slot.Item, platform).Map(clicks => new Placement(slot.Group, slot.Index, ButtonId(id, slot.Name, slot.Occurrence),
                    Some((slot.Item, clicks, FlyoutId(owner, slot.Name, slot.Occurrence)))))
                .GroupBy(static slot => slot.Group)
                .OrderBy(static group => group.Key)
                .Index()
            from button in cluster.Index is 0 ? cluster.Item.AsEnumerable() : cluster.Item.Prepend(Placement.Spacer(id, cluster.Item.Key))
            select (Platform: platform, Cell: button);

        return toSeq(layout.GroupBy(static row => (row.Cell.Group, row.Cell.Index, Route: row.Cell.Activation.Map(static held => held.Route)))
                .OrderBy(static group => group.Key.Group).ThenBy(static group => group.Key.Index))
            .Traverse(group => {
                var first = group.First();
                bool shared = group.Count() == hosts.Count;
                HostPlatforms platform = shared ? scope : first.Platform;
                return first.Cell.Activation
                    .Map(held => Button(document, shared || scope != HostPlatforms.All ? first.Cell.Id : Uuid.NewNameBased(first.Cell.Id, platform.Key),
                        held.Item, held.Route, held.Flyout, platform))
                    .IfNone(() => new RuiElement(new XElement("tool_bar_item",
                        new XAttribute("guid", first.Cell.Id), new XAttribute("button_style", "spacer"), Platforms(platform)), [], []));
            }).As()
            .Map(buttons => {
                Option<IconResource> art = toolbar.Presentation.Icon || document.DefaultIcon;
                return new RuiElement(new XElement("tool_bar",
                    new XAttribute("guid", id),
                    Bitmap(document, art).ToSeq(),
                    Platforms(scope),
                    toolbar.Presentation.Display.Map(static display => new XAttribute("item_display_style", display.Key)).ToSeq(),
                    document.Text.Of("text", toolbar.Presentation.Caption),
                    buttons.Map(static button => button.Element)),
                    buttons.Bind(static button => button.Scripts), art.ToSeq());
            });
    }

    private static Fin<RuiElement> Button(RuiDocument document, Guid id, CommandItem<Macro> item, Clicks clicks, Guid flyout, HostPlatforms scope)
        => from identified in Fault.Unless(item is not CommandItem<Macro>.Link link || (link.File != Guid.Empty && link.Toolbar != Guid.Empty),
               RhinoReason.Invalid, item.Presentation.Name)
           from accepted in Fault.Unless(Spared(item.Enabled)
               && (clicks.Left.ToSeq() + clicks.Right.ToSeq()).ForAll(static run => Spared(run.Enabled) && Spared(run.Marked)),
               RuiReason.Unsupported, item.Presentation.Name)
           let linked = clicks.Linked ? Linked(item, flyout) : None
           let visual = item.Presentation with {
               Help = item.Presentation.Help || clicks.Left.Bind(static run => run.Presentation.Help),
               Icon = item.Presentation.Icon || clicks.Left.Bind(static run => run.Presentation.Icon) || clicks.Right.Bind(static run => run.Presentation.Icon),
               Display = item.Presentation.Display || clicks.Left.Bind(static run => run.Presentation.Display),
           }
           from left in document.Script(clicks.Left.Map(static run => run.Action), visual)
           from right in clicks.Right.Traverse(run => document.Script(Some(run.Action), run.Presentation)).As()
           select new RuiElement(new XElement("tool_bar_item",
                 new XAttribute("guid", id),
                 linked.Bind(static held => held.Style.ButtonStyle).Map(static style => new XAttribute("button_style", style)).ToSeq(),
                 visual.Shown.ToSeq().Bind(static display
                     => Seq(new XAttribute("button_display_mode", display.Key), new XAttribute("display_style_from_parent", bool.FalseString))),
                 Platforms(scope),
                 document.Text.Of("text", visual.Caption),
                 document.Text.Of("button_text", visual.Caption),
                 new XElement("left_macro_id", left.Id),
                 right.Map(static held => new XElement("right_macro_id", held.Id)).ToSeq(),
                 linked.Map(static held => held.Link).ToSeq()),
               left.Cons(right.ToSeq()), []);

    private static Option<(FlyoutStyle Style, XElement Link)> Linked(CommandItem<Macro> item, Guid owner)
        => item switch {
            CommandItem<Macro>.Choice choice => (choice.Flyout, new XElement("link", new XAttribute("style", choice.Flyout.LinkStyle), owner)),
            CommandItem<Macro>.Menu menu => (menu.Flyout, new XElement("link", new XAttribute("style", menu.Flyout.LinkStyle), owner)),
            CommandItem<Macro>.Link link
                => (link.Flyout, new XElement("link", new XAttribute("style", link.Flyout.LinkStyle), new XAttribute("source_file_guid", link.File), link.Toolbar)),
            CommandItem<Macro>.Run => None,
        };

    private static bool Spared(Option<Condition<Option<RhinoDoc>>> rule) => rule.ForAll(static held => held.Menus);

    // --- [ICONS]

    public static Fin<XElement> Icon(RuiDocument document, IconResource icon)
        => icon switch {
            IconResource.Embedded { Assembly: var assembly, Id: var id }
                => Svg(assembly, Seq(Variant(id, document.Target.ResourceSuffix), id)).ToFin(Fault.Of(RuiReason.Missing, id)).Map(light =>
                new XElement("icon",
                    new XAttribute("guid", document.IconId(icon)),
                    new XAttribute("name", id),
                    new XElement("light", light.Drawing),
                    Svg(assembly, Seq(light.Key, id).Map(static key => Variant(key, "_darkmode"))).Map(static dark => new XElement("dark", dark.Drawing)).ToSeq())),
            IconResource.Host { Id: var id } => new XElement("icon", new XAttribute("guid", document.IconId(icon)), new XAttribute("resource", id)),
        };

    private static string Variant(string id, string suffix) => Path.ChangeExtension(id, extension: null) + suffix + Path.GetExtension(id);

    private static Option<(string Key, XElement Drawing)> Svg(Assembly assembly, Seq<string> keys) => keys.Choose(key => Read(assembly, key).Map(drawing => (Key: key, Drawing: drawing))).Head;

    private static Option<XElement> Read(Assembly assembly, string key) {
        using Stream? stream = assembly.GetManifestResourceStream(key);
        return Optional(stream).Map(static held => XElement.Load(held));
    }
}
