using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Runtime.Loader;
using System.Runtime.Versioning;
using System.Text;
using System.Xml;
using System.Xml.Linq;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.FileIO;
using SuperLinq;
using UUIDNext;

namespace Rasm.Rhino.Rui;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Translations(HashMap<EqInt, int, HashMap<EqStringOrdinal, string, string>> Tables) {

    // --- [LOCALIZATION]

    public static int English { get; } = CultureInfo.GetCultureInfo("en-US").LCID;

    public XElement Of(string name, string english)
        => new(name, new XElement(Locale(English), english),
            Tables.Remove(English).AsEnumerable().Choose(table => table.Value.Find(english).Map(local => new XElement(Locale(table.Key), local))));

    private static string Locale(int lcid) => string.Create(CultureInfo.InvariantCulture, $"locale_{lcid}");

    // --- [RESOURCES]

    public static Translations Read(Assembly plugIn)
        => new([.. toSeq(plugIn.GetManifestResourceNames())
            .Filter(static name => name.Contains(".Localization.", StringComparison.Ordinal) && name.EndsWith(".xml", StringComparison.OrdinalIgnoreCase))
            .Choose(name => from lcid in Culture(Path.GetExtension(Path.GetFileNameWithoutExtension(name)).TrimStart('.')) from rows in Rows(plugIn, name) select (Lcid: lcid, Rows: rows))
            .GroupBy(static entry => entry.Lcid)
            .Select(static locale => (locale.Key, HashMap<EqStringOrdinal, string, string>().TryAddRange(locale.SelectMany(static entry => entry.Rows)
                .OrderBy(static row => row.Contextual).Select(static row => (row.Key, row.Local)))))]);

    private static Option<int> Culture(string segment)
        => parseInt(segment) || Try.lift(() => CultureInfo.GetCultureInfo(segment).LCID).Run().ToOption();

    private static Option<Seq<(string Key, bool Contextual, string Local)>> Rows(Assembly plugIn, string resource)
        => Optional(plugIn.GetManifestResourceStream(resource)).Map(static stream => {
            using Stream owned = stream;
            return toSeq(XDocument.Load(owned).Descendants("RMASTRING"))
                .Choose(static row => from english in Optional(row.Attribute("English")?.Value)
                                      from local in Optional(row.Attribute("Localized")?.Value)
                                      let parts = english.Split("[[", 2)
                                      select (Key: parts[0], Contextual: parts.Length > 1, Local: local));
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RuiFiles {

    // --- [FILES]

    internal static IO<Unit> Write(string plugIn, string rui)
        => from loaded in IO.lift(() => Loaded(plugIn))
           from document in IO.lift(loaded.Definition.Bind(static definition => definition.Toolbars.Map(declared => (Declared: declared, definition.Commands)))
               .Traverse(held => Document(loaded.PlugIn, held.Declared, held.Commands)).As())
           from written in document.Match(
               Some: held => IO.lift(OutputPath.Of(rui)).Bind(path => FilePublication.Write(path, overwrite: true, stream => IO.lift(() => {
                   using XmlWriter writer = XmlWriter.Create(stream, new XmlWriterSettings { Encoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false), OmitXmlDeclaration = true, Indent = true });
                   held.Save(writer);
               }))),
               None: () => IO.lift(() => File.Delete(rui))
                   .Catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(unit)))
           select written;

    private static Fin<(Assembly PlugIn, Option<PlugInDefinition> Definition)> Loaded(string plugIn)
        => (from loaded in Try.lift(() => (AssemblyLoadContext.GetLoadContext(typeof(RuiFiles).Assembly) ?? AssemblyLoadContext.Default).LoadFromAssemblyPath(Path.GetFullPath(plugIn))).Run()
            from definition in Try.lift(() => Declared(loaded)).Run()
            select (loaded, definition))
        .MapFail(error => error.IsType<Fault<RuiReason>>() ? error : Fault.Of(RuiReason.Unloadable, Path.GetFileName(plugIn), inner: error));

    // --- [DOCUMENTS]

    private static Fin<Option<PlugInDefinition>> Declared(Assembly plugIn)
        => (from type in toSeq(plugIn.GetTypes())
            where !type.IsInterface && !type.ContainsGenericParameters
            from contract in toSeq(type.GetInterfaces())
            where contract == typeof(IDefined<PlugInDefinition>) || contract == typeof(IDefined<RendererDefinition>)
                || contract == typeof(IDefined<FileDefinition<FileReadOptions>>) || contract == typeof(IDefined<FileDefinition<FileWriteOptions>>)
            from getter in toSeq(type.GetInterfaceMap(contract).TargetMethods.OfType<MethodInfo>())
            select getter).DistinctBy(static getter => (getter.DeclaringType, getter.MetadataToken)).ToArray() switch {
                [] => Option<PlugInDefinition>.None,
                [var getter] => getter.Invoke(obj: null, parameters: null) switch {
                    PlugInDefinition direct => Some(direct),
                    RendererDefinition rendering => Some(rendering.PlugIn),
                    FileDefinition<FileReadOptions> reading => Some(reading.PlugIn),
                    FileDefinition<FileWriteOptions> writing => Some(writing.PlugIn),
                    _ => Fault.Of(RuiReason.Unloadable, getter.DeclaringType),
                },
                var getters => Fault.Of(RuiReason.Ambiguous, toSeq(getters).Map(static getter => getter.DeclaringType?.FullName)),
            };

    internal static Fin<XDocument> Document(Assembly plugIn, RuiFile declared, Seq<PlugInCommand> registered)
        => from file in PlugInRegistry.Identity(plugIn).MapFail(error => Fault.Of(RuiReason.Unidentified, plugIn.GetName().Name, inner: error))
           let text = Translations.Read(plugIn)
           let platform = Targeted(plugIn)
           let groups = Groups(declared.Groups)
           let tabs = groups.Bind(held => Tabs(held.Group, held.Scope).Map(tab => (Id: TabId(Toolbars.GroupId(file, held.Group), tab.Index), tab.Toolbar, tab.Scope)))
           let copies = toSeq(tabs.GroupBy(tab => BarId(file, tab.Toolbar, tab.Scope)).SelectMany(static held =>
               held.DistinctBy(static tab => tab.Id).Skip(1).Select(tab => (Tab: tab.Id, Bar: Uuid.NewNameBased(held.Key, tab.Id.ToString("D")), tab.Toolbar, tab.Scope))))
           let copied = toHashMap(copies.Map(static held => (held.Tab, held.Bar)))
           let defaultIcon = IconResource.PlugIn(plugIn)
           let toolbars = Reached(declared.Toolbars.Map(static toolbar => (Toolbar: toolbar, Scope: toolbar.Appearance.Platforms)) + tabs.Map(static tab => (tab.Toolbar, tab.Scope)))
           let macros = Macros(toolbars.Bind(static held => held.Toolbar.Groups) + declared.Extensions.Bind(static menu => menu.Groups) + declared.Menus.Bind(static menu => menu.Groups))
           let arts = toSeq((toolbars.Choose(held => held.Toolbar.Appearance.Icon | defaultIcon) + macros.Choose(static held => held.Appearance.Icon)).DistinctBy(art => IconId(file, art)))
           from elements in (
                   arts.Traverse(art => Icon(file, platform, art)).As(),
                   (toolbars.Map(held => (Id: BarId(file, held.Toolbar, held.Scope), held.Toolbar, held.Scope)) + copies.Map(static held => (Id: held.Bar, held.Toolbar, held.Scope)))
                       .Traverse(held => Bar(file, text, held.Id, held.Toolbar, held.Scope, defaultIcon)).As().Bind(Unique),
                   Unique(groups.Map(held => Group(file, text, held.Group, held.Scope, copied))),
                   Unique(macros.Map(held => MacroItem(file, text, held.Macro, held.Appearance))),
                   Commanded(registered, macros))
               .Apply(static (icons, bars, tabbed, scripts, _) => (Icons: icons, Bars: bars, Groups: tabbed, Macros: scripts)).As()
           select new XDocument(new XElement("RhinoUI",
               new XAttribute("major_ver", 5), new XAttribute("minor_ver", 0), new XAttribute("guid", file), new XAttribute("plug_in_guid", file),
               new XElement("extend_rhino_menus", declared.Extensions.IsEmpty ? Seq<XElement>() : Seq(Extended(file, text, declared.Extensions))),
               new XElement("menus", declared.Menus.Map(menu => Menu(file, text, menu))),
               new XElement("tool_bar_groups", elements.Groups),
               new XElement("tool_bars", elements.Bars),
               new XElement("macros", elements.Macros),
               new XElement("icons", elements.Icons),
               new XElement("bitmaps")));

    private static Fin<Seq<XElement>> Unique(Seq<XElement> elements)
        => toSeq(elements.GroupBy(static element => element.Attribute("guid")?.Value, StringComparer.Ordinal)).Traverse(static held => held.Distinct<XElement>(XNode.EqualityComparer).ToArray() switch {
            [var only] => (Fin<XElement>)only,
            var repeated => Fault.Of(RuiReason.Repeated, repeated[0].Elements("text").First().Value),
        }).As();

    private static Fin<Unit> Commanded(Seq<PlugInCommand> registered, Seq<(Option<Macro> Macro, CommandAppearance Appearance)> macros)
        => toSeq(macros.Choose(static held => held.Macro.Bind(static macro => macro.Registered)).DistinctBy(static command => command.EnglishName, StringComparer.Ordinal))
            .Traverse(command => Fault.Unless(registered.Exists(own => string.Equals(own.EnglishName, command.EnglishName, StringComparison.Ordinal)), RuiReason.Unregistered, command.EnglishName))
            .As().Map(static _ => unit);

    private static RuiPlatforms Targeted(Assembly plugIn)
        => toSeq(RuiPlatforms.Items).Filter(platform => platform != RuiPlatforms.Both && plugIn.GetCustomAttributes<SupportedOSPlatformAttribute>()
            .Any(supported => supported.PlatformName.StartsWith(platform.PlatformName, StringComparison.OrdinalIgnoreCase))) switch {
                [var only] => only,
                _ => RuiPlatforms.Both,
            };

    // --- [REACH]

    private static Seq<(ToolbarGroupRow Group, RuiPlatforms Scope)> Groups(Seq<ToolbarGroupRow> declared)
        => toSeq(declared.SelectMany(static root => SuperEnumerable.TraverseDepthFirst((Group: root, Scope: root.Appearance.Platforms),
                static held => Tabs(held.Group, held.Scope).Choose(static tab => tab.Sidebar)))
            .Where(static held => !Tabs(held.Group, held.Scope).IsEmpty)
            .GroupBy(static held => held.Group, ReferenceEqualityComparer.Instance)
            .Select(static rows => rows.Aggregate(static (first, next) => first.Scope == next.Scope ? first : (first.Group, RuiPlatforms.Both))));

    private static Seq<(ToolbarRow Toolbar, RuiPlatforms Scope, int Index, Option<(ToolbarGroupRow Group, RuiPlatforms Scope)> Sidebar)> Tabs(ToolbarGroupRow owner, RuiPlatforms allowed)
        => from held in toSeq(owner.Tabs).Map(static (tab, index) => (Tab: tab, Index: index))
           from scope in Within(allowed, held.Tab.Toolbar.Appearance.Platforms).ToSeq()
           let sidebar = from groupRow in held.Tab.Sidebar
                         from platform in Within(scope, groupRow.Appearance.Platforms)
                         where toSeq(groupRow.Tabs).Exists(tab => Within(platform, tab.Toolbar.Appearance.Platforms).IsSome)
                         select (Group: groupRow, Scope: platform)
           select (held.Tab.Toolbar, scope, held.Index, sidebar);

    private static Seq<(ToolbarRow Toolbar, RuiPlatforms Scope)> Reached(Seq<(ToolbarRow Toolbar, RuiPlatforms Scope)> toolbars)
        => toolbars.Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static held => held.Toolbar.Groups.Flatten().Choose(command =>
            from linked in Linked(command)
            from scope in Within(held.Scope, linked.Appearance.Platforms)
            select (linked, scope)))));

    private static Option<ToolbarRow> Linked(Command<Macro> command)
        => command.Switch(
            run: static _ => Option<ToolbarRow>.None,
            choice: static choice => Some(new ToolbarRow(choice.Appearance with { Display = None }, Seq(choice.Members.Map(static member => (Command<Macro>)member)))),
            menu: static menu => Some(new ToolbarRow(menu.Appearance with { Display = None }, menu.Groups)));

    private static Option<Command<Macro>.Run> Press(Command<Macro> command, RuiPlatforms scope)
        => command.Switch(
            scope,
            run: static (_, run) => Some(run),
            choice: static (on, choice) => choice.Members.Find(run => Within(on, run.Appearance.Platforms) == Some(on)),
            menu: static (on, menu) => menu.Primary.Filter(run => Within(on, run.Appearance.Platforms) == Some(on)));

    private static Seq<(Option<Macro> Macro, CommandAppearance Appearance)> Macros(Seq<Seq<Command<Macro>>> groups)
        => toSeq(groups.Flatten().SelectMany(static root => SuperEnumerable.TraverseDepthFirst(root, static command => command.Switch(
            run: static _ => Seq<Command<Macro>>(),
            choice: static choice => choice.Members.Map<Command<Macro>>(static member => member),
            menu: static menu => menu.Groups.Flatten())))
            .SelectMany(static command =>
                from scope in toSeq(RuiPlatforms.Items).Choose(platform => Within(platform, command.Appearance.Platforms)).Distinct()
                let pressed = Press(command, scope)
                from binding in (pressed.Map(static run => run.Invoke), command.Appearance).Cons(pressed.Bind(static run => run.Alternate)
                    .Map(static alternate => (Some(alternate.Invoke), alternate.Appearance)).ToSeq())
                select binding));

    // --- [IDENTIFIERS]

    private static Guid BarId(Guid file, ToolbarRow toolbar, RuiPlatforms scope)
        => Uuid.NewNameBased(file, $"tool_bar/{toolbar.Appearance.Name}") switch {
            var id when scope == toolbar.Appearance.Platforms => id,
            var id => Uuid.NewNameBased(id, scope.Key),
        };

    private static Guid TabId(Guid groupId, int index) => Toolbars.ItemId(groupId, "tool_bar_group_item", index);

    private static Guid MacroId(Guid file, Option<Macro> macro, CommandAppearance appearance) => Uuid.NewNameBased(file, $"macro_item/{appearance.Name}/{macro.Map(static held => held.Text).IfNone("")}");

    private static Guid IconId(Guid file, IconResource art) => Uuid.NewNameBased(file, $"icon/{art.Assembly.GetName().Name}/{art.Id}");

    // --- [ELEMENTS]

    private static Seq<XAttribute> Platforms(RuiPlatforms platforms)
        => platforms == RuiPlatforms.Both ? Seq<XAttribute>() : Seq(new XAttribute("platforms", platforms.Key));

    private static Option<RuiPlatforms> Within(RuiPlatforms scope, RuiPlatforms own)
        => (scope, own) switch {
            var (outer, inner) when outer == RuiPlatforms.Both => Some(inner),
            var (outer, inner) when inner == RuiPlatforms.Both || inner == outer => Some(outer),
            _ => None,
        };

    private static XElement Group(Guid file, Translations text, ToolbarGroupRow group, RuiPlatforms scope, HashMap<Guid, Guid> copied)
        => (Id: Toolbars.GroupId(file, group), Tabs: Tabs(group, scope)) switch {
            var (id, tabs) => new("tool_bar_group",
                new XAttribute("guid", id),
                new XAttribute("dock_bar_guid64", Uuid.NewNameBased(id, "dock_bar")),
                new XAttribute("hide_single_tab", group.HideSingleTab),
                group.Selected.Bind(selected => tabs.Find(held => string.Equals(held.Toolbar.Appearance.Name, selected.Appearance.Name, StringComparison.Ordinal)))
                    .Map(held => new XAttribute("active_tool_bar_group", TabId(id, held.Index))).ToSeq(),
                text.Of("text", group.Appearance.Caption),
                new XElement("dock_bar_info",
                    new XAttribute("visible", group.Visible),
                    new XAttribute("floating", group.Placement is ToolbarPlacement.Floating),
                    new XAttribute("dock_location_u", group.Placement.Side.Site),
                    new XAttribute("dock_location", group.Placement.Side.Key),
                    (group.Placement as ToolbarPlacement.Floating)?.Bounds.ToSeq().Bind(static bounds => Seq(
                        new XAttribute("float_point", string.Create(CultureInfo.InvariantCulture, $"{bounds.X},{bounds.Y}")),
                        new XAttribute("float_size", string.Create(CultureInfo.InvariantCulture, $"{bounds.Width},{bounds.Height}"))))),
                tabs.Map(held => TabId(id, held.Index) switch {
                    var tabId => new XElement("tool_bar_group_item",
                        new XAttribute("guid", tabId),
                        text.Of("text", held.Toolbar.Appearance.Caption),
                        held.Sidebar.Map(sidebar => new XElement("sidebar", Toolbars.GroupId(file, sidebar.Group))).ToSeq(),
                        new XElement("tool_bar_id", copied.Find(tabId).IfNone(() => BarId(file, held.Toolbar, held.Scope)))),
                })),
        };

    private static Fin<XElement> Bar(Guid file, Translations text, Guid id, ToolbarRow toolbar, RuiPlatforms scope, Option<IconResource> defaultIcon)
        => from groups in toolbar.Groups.Map(cluster => cluster.Choose(command => Within(scope, command.Appearance.Platforms).Map(platform => (Command: command, Platform: platform))))
            .Filter(static cluster => !cluster.IsEmpty)
            .Traverse(cluster => cluster.Traverse(held => Button(file, text, held.Command, held.Platform)).As()).As()
           select new XElement("tool_bar",
               new XAttribute("guid", id),
               Bitmap(file, toolbar.Appearance with { Icon = toolbar.Appearance.Icon | defaultIcon }).ToSeq(),
               Platforms(scope),
               toolbar.Appearance.Display.Map(static display => new XAttribute("item_display_style", display.Key)).ToSeq(),
               text.Of("text", toolbar.Appearance.Caption),
               groups.Intersperse(Seq(Spacer)).Flatten().Map((item, index) => item(Toolbars.ItemId(id, "tool_bar_item", index))));

    private static Fin<Func<Guid, Seq<XElement>>> Button(Guid file, Translations text, Command<Macro> command, RuiPlatforms scope) {
        CommandAppearance appearance = command.Appearance;
        (RuiPlatforms Platform, Option<Command<Macro>.Run> Left, Option<Command<Macro>.Run> Right)[] separate = [
            .. from platform in scope == RuiPlatforms.Both ? toSeq(RuiPlatforms.Items).Filter(static held => held != RuiPlatforms.Both) : Seq(scope)
               let left = Press(command, platform)
               let right = left.Bind(static run => run.Alternate).Filter(run => Within(platform, run.Appearance.Platforms) == Some(platform))
               select (platform, left, right),
        ];
        Seq<(RuiPlatforms Platform, Option<Command<Macro>.Run> Left, Option<Command<Macro>.Run> Right)> routed =
            separate is [var first, var second] && first.Left == second.Left && first.Right == second.Right
                ? Seq((scope, first.Left, first.Right))
                : toSeq(separate);
        return Fault.Unless(command.Enabled.IsNone && routed.ForAll(static route =>
                (route.Left.ToSeq() + route.Right.ToSeq()).ForAll(static run => run.Enabled.IsNone && run.Marked.IsNone)), RuiReason.Unsupported, appearance.Name)
            .Map(_ => (Func<Guid, Seq<XElement>>)(id => routed.Map(route => new XElement("tool_bar_item",
                new XAttribute("guid", routed.Count is 1 ? id : Uuid.NewNameBased(id, route.Platform.Key)),
                appearance.Presented.ToSeq().Bind(static display => Seq(new XAttribute("button_display_mode", display.Key), new XAttribute("display_style_from_parent", bool.FalseString))),
                Platforms(route.Platform),
                text.Of("text", appearance.Caption),
                new XElement("left_macro_id", MacroId(file, route.Left.Map(static run => run.Invoke), appearance)),
                route.Right.Map(run => new XElement("right_macro_id", MacroId(file, run.Invoke, run.Appearance))).ToSeq(),
                Linked(command).Map(bar => new XElement("link", new XAttribute("style", command is Command<Macro>.Choice ? "float_to_top" : "normal"), BarId(file, bar, scope))).ToSeq()))));
    }

    private static Seq<XElement> Spacer(Guid id) => Seq(new XElement("tool_bar_item", new XAttribute("guid", id), new XAttribute("button_style", "spacer")));

    private static XElement MacroItem(Guid file, Translations text, Option<Macro> macro, CommandAppearance appearance)
        => new("macro_item",
            new XAttribute("guid", MacroId(file, macro, appearance)),
            Bitmap(file, appearance).ToSeq(),
            Platforms(appearance.Platforms),
            text.Of("text", appearance.Caption),
            appearance.Help.ToSeq().Bind(help => Seq(text.Of("tooltip", help), text.Of("help_text", help))),
            text.Of("button_text", appearance.Caption),
            text.Of("menu_text", appearance.Caption),
            macro.Map(static held => new XElement("script", held.Text)).ToSeq());

    // --- [ICONS]

    private const string DarkMode = "_darkmode";

    private static Option<XAttribute> Bitmap(Guid file, CommandAppearance appearance)
        => appearance.Icon.Map(art => new XAttribute("bitmap_id", IconId(file, art)));

    private static Fin<XElement> Icon(Guid file, RuiPlatforms platform, IconResource art)
        => from drawn in (Embedded(art.Assembly, Variant(art.Id, platform.ResourceSuffix)) | Embedded(art.Assembly, art.Id)).ToFin(Fault.Of(RuiReason.Missing, art.Id))
           from light in Svg(art.Assembly, drawn).ToFin(Fault.Of(RuiReason.Missing, drawn))
           select new XElement("icon",
               new XAttribute("guid", IconId(file, art)),
               new XAttribute("name", art.Id),
               new XElement("light", light),
               (Svg(art.Assembly, Variant(drawn, DarkMode)) | Svg(art.Assembly, Variant(art.Id, DarkMode))).Map(static dark => new XElement("dark", dark)).ToSeq());

    private static string Variant(string id, string suffix) => Path.GetFileNameWithoutExtension(id) + suffix + Path.GetExtension(id);

    private static Option<string> Embedded(Assembly assembly, string name) => Optional(assembly.GetManifestResourceInfo(name)).Map(_ => name);

    private static Option<XElement> Svg(Assembly assembly, string key) {
        using Stream? stream = assembly.GetManifestResourceStream(key);
        return Optional(stream).Map(XElement.Load);
    }

    // --- [MENUS]

    private static XElement Extended(Guid file, Translations text, Seq<MenuExtension> extensions)
        => new("menu", new XAttribute("guid", Toolbars.ExtensionsId(file)),
            extensions.Bind(extension => MenuRows(file, text, Toolbars.Entries(file, extension), Some(extension.Text), extension.Platforms)));

    private static XElement Menu(Guid file, Translations text, Command<Macro>.Menu menu)
        => new("menu", new XAttribute("guid", Toolbars.MenuId(file, menu)), Platforms(menu.Appearance.Platforms), text.Of("text", menu.Appearance.Caption),
            MenuRows(file, text, Toolbars.Entries(file, menu), None, menu.Appearance.Platforms));

    private static Seq<XElement> MenuRows(Guid file, Translations text, Seq<MenuEntry> entries, Option<string> path, RuiPlatforms scope)
        => toSeq(entries.Choose(entry => Entry(file, text, entry, path, scope).Map(element => (Separator: entry is MenuEntry.Separator, Element: element)))
            .Segment(static row => row.Separator).Where(static rows => rows.Any(static row => !row.Separator))
            .SelectMany(static (rows, index) => rows.SkipWhile(row => row.Separator && index is 0)).Select(static row => row.Element));

    private static Option<XElement> Entry(Guid file, Translations text, MenuEntry entry, Option<string> path, RuiPlatforms scope)
        => entry.Switch(
            (File: file, Text: text, Placed: path.Map(static held => new XAttribute("ExtendRhinoMenu", held)).ToSeq(), Scope: scope),
            separator: static (at, separator) => Some(new XElement("menu_item", new XAttribute("guid", separator.Id), at.Placed, Platforms(at.Scope), new XAttribute("item_type", "separator"))),
            item: static (at, item) => Within(at.Scope, item.Run.Appearance.Platforms).Map(platform => new XElement("menu_item",
                new XAttribute("guid", item.Id),
                at.Placed,
                Platforms(platform),
                item.Run.Marked.Map(_ => new XAttribute("item_type", item.Mark.Key)).ToSeq(),
                item.Run.Enabled.IsSome || item.Run.Marked.IsSome ? Seq(new XAttribute("DemandLoadUpdatePlugIn", value: true)) : Seq<XAttribute>(),
                at.Text.Of("text", item.Run.Appearance.Caption),
                new XElement("macro_id", MacroId(at.File, item.Run.Invoke, item.Run.Appearance)))),
            submenu: static Option<XElement> (at, submenu) =>
                from platform in Within(at.Scope, submenu.Menu.Appearance.Platforms)
                let children = MenuRows(at.File, at.Text, submenu.Children, None, platform)
                where !children.IsEmpty
                select new XElement("menu",
                    new XAttribute("guid", submenu.Id),
                    at.Placed,
                    Platforms(platform),
                    at.Text.Of("text", submenu.Menu.Appearance.Caption),
                    children));
}
