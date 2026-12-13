using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using System.Runtime.Versioning;
using System.Text;
using System.Xml;
using System.Xml.Linq;
using LanguageExt.ClassInstances;
using Rasm.Rhino.Commands;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.PlugIns;
using Rasm.Rhino.UI;
using Rasm.Rhino.UI.Rows;
using Rasm.Rhino.UI.Styling;
using SuperLinq;
using UUIDNext;

namespace Rasm.Rhino.Rui;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Translations(HashMap<EqInt, int, HashMap<EqStringOrdinal, string, string>> Tables) {

    // --- [LOCALIZATION]

    public static int English { get; } = CultureInfo.GetCultureInfo("en-US").LCID;

    public XElement Of(string name, string english) =>
        new(name, new XElement(Locale(English), english),
            Tables.Remove(English).AsEnumerable().Choose(table => table.Value.Find(english).Map(local => new XElement(Locale(table.Key), local))));

    private static string Locale(int lcid) => string.Create(CultureInfo.InvariantCulture, $"locale_{lcid}");

    // --- [RESOURCES]

    public static Translations Read(Assembly plugIn) =>
        new([.. toSeq(plugIn.GetManifestResourceNames())
            .Filter(static name => name.Contains(".Localization.", StringComparison.Ordinal) && name.EndsWith(".xml", StringComparison.OrdinalIgnoreCase))
            .Choose(name => from lcid in Culture(Path.GetExtension(Path.GetFileNameWithoutExtension(name)).TrimStart('.')) from rows in Rows(plugIn, name) select (Lcid: lcid, Rows: rows))
            .GroupBy(static entry => entry.Lcid)
            .Select(static locale => (locale.Key, HashMap<EqStringOrdinal, string, string>().TryAddRange(locale.SelectMany(static entry => entry.Rows)
                .OrderBy(static row => row.Contextual).Select(static row => (row.Key, row.Local)))))]);

    private static Option<int> Culture(string segment) =>
        parseInt(segment) || Try.lift(() => CultureInfo.GetCultureInfo(segment).LCID).Run().ToOption();

    private static Option<Seq<(string Key, bool Contextual, string Local)>> Rows(Assembly plugIn, string resource) =>
        Optional(plugIn.GetManifestResourceStream(resource)).Map(static stream => {
            using Stream owned = stream;
            return toSeq(XDocument.Load(owned).Descendants("RMASTRING"))
                .Choose(static row => from english in Optional(row.Attribute("English")?.Value)
                                      from local in Optional(row.Attribute("Localized")?.Value)
                                      let parts = english.Split("[[", 2)
                                      select (Key: parts[0], Contextual: parts.Length > 1, Local: local));
        });
}

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class RuiReason : IFaultReason {
    public static readonly RuiReason Malformed = new("RUI0001", "is not a <project> <plug-in> <toolbar file> <references> argument list");
    public static readonly RuiReason Unloadable = new("RUI0002", "fails to load with its references");
    public static readonly RuiReason Unidentified = new("RUI0003", "carries no GuidAttribute plug-in id");
    public static readonly RuiReason Unsupported = new("RUI0004", "carries an enabled or marked rule, which a toolbar button cannot update");
    public static readonly RuiReason Repeated = new("RUI0005", "names more than one distinct toolbar file element");
    public static readonly RuiReason Missing = new("RUI0006", "is no embedded resource of its assembly");
    public static readonly RuiReason Unregistered = new("RUI0007", "runs in a macro but is no command the plug-in registers");
    public static readonly RuiReason Failed = new("RUI0008", "failed");

    public string Message { get; }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PlugInContext(FrozenDictionary<string, string> located) : AssemblyLoadContext(nameof(PlugInContext)) {
    private static readonly FrozenSet<string> s_shared =
        Directory.EnumerateFiles(RuntimeEnvironment.GetRuntimeDirectory(), "*.dll").Select(Path.GetFileNameWithoutExtension).OfType<string>().ToFrozenSet(StringComparer.OrdinalIgnoreCase);

    private static readonly Func<string, string, (string Code, string Message)[]> s_run = RuiFiles.Run;

    public static PlugInContext Of(Seq<string> references) =>
        new((references + toSeq(Directory.EnumerateFiles(AppContext.BaseDirectory, "*.dll")))
            .DistinctBy(static path => Path.GetFileNameWithoutExtension(path), StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static path => Path.GetFileNameWithoutExtension(path), static path => path, StringComparer.OrdinalIgnoreCase));

    public Seq<(string Code, string Message)> Run(string plugIn, string rui) =>
        LoadFromAssemblyPath(s_run.Method.Module.Assembly.Location).ManifestModule.ResolveMethod(s_run.Method.MetadataToken) switch {
            MethodInfo run => toSeq(run.CreateDelegate<Func<string, string, (string Code, string Message)[]>>()(plugIn, rui)),
            _ => Seq(RuiFiles.Diagnostic(Fault.Of(RuiReason.Unloadable, s_run.Method.Name))),
        };

    protected override Assembly? Load(AssemblyName assemblyName) =>
        assemblyName.Name is { } name && !s_shared.Contains(name) && located.TryGetValue(name, out string? path) ? LoadFromAssemblyPath(path) : null;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RuiFiles {

    // --- [FILES]

    internal static (string Code, string Message)[] Run(string plugIn, string rui) =>
        [.. Write(plugIn, rui).RunSafe().Match(Succ: static _ => Seq<(string Code, string Message)>(), Fail: static error => toSeq(error.AsIterable()).Map(Diagnostic))];

    internal static IO<Unit> Write(string plugIn, string rui) =>
        from loaded in IO.lift(() => Loaded(plugIn))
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

    private static Fin<(Assembly PlugIn, Option<PlugInDefinition> Definition)> Loaded(string plugIn) =>
        (from loaded in Try.lift(() => (AssemblyLoadContext.GetLoadContext(typeof(RuiFiles).Assembly) ?? AssemblyLoadContext.Default).LoadFromAssemblyPath(Path.GetFullPath(plugIn))).Run()
         from definition in Try.lift(() => Declared(loaded)).Run()
         select (loaded, definition))
        .MapFail(error => Fault.Of(RuiReason.Unloadable, Path.GetFileName(plugIn), inner: error));

    internal static (string Code, string Message) Diagnostic(Error leaf) =>
        leaf.Filter<Fault<RuiReason>>().Head is Fault<RuiReason> fault
            ? (fault.Reason.IfNone(RuiReason.Failed).Key, string.Join(": ", Seq(fault.Message) + fault.Inner.Map(static inner => inner.Message).ToSeq()))
            : (RuiReason.Failed.Key, leaf.Message);

    // --- [DOCUMENTS]

    private static Option<PlugInDefinition> Declared(Assembly plugIn) =>
        (from type in PlugInRegistry.Types(plugIn)
         from contract in toSeq(type.GetInterfaces())
         where contract.IsConstructedGenericType && contract.GetGenericTypeDefinition() == typeof(IDefined<>)
         from reach in contract.GenericTypeArguments[0] switch {
             var kind when kind == typeof(PlugInDefinition) => Seq<Func<object, object?>>(static held => held),
             var kind => toSeq(kind.GetProperties()).Filter(static property => property.PropertyType == typeof(PlugInDefinition)).Map(static property => (Func<object, object?>)property.GetValue),
         }
         from definition in Optional(type.GetProperty(nameof(IDefined<>.Definition), BindingFlags.Public | BindingFlags.Static)?.GetValue(obj: null)).ToSeq()
         select reach(definition) as PlugInDefinition)
        .Choose(Optional).Head;

    internal static Fin<XDocument> Document(Assembly plugIn, RuiFile declared, Seq<PlugInCommand> registered) =>
        from file in PlugInRegistry.Identity(plugIn).MapFail(error => Fault.Of(RuiReason.Unidentified, plugIn.GetName().Name, inner: error))
        let text = Translations.Read(plugIn)
        let platform = Targeted(plugIn)
        let groups = declared.Groups + declared.Groups.Bind(static toolbarGroup => toSeq(toolbarGroup.Tabs)).Choose(static tab => tab.Sidebar)
        let toolbars = Reached(declared.Toolbars + groups.Bind(static toolbarGroup => toSeq(toolbarGroup.Tabs)).Map(static tab => tab.Toolbar))
            .Map(toolbar => toolbar with { Appearance = toolbar.Appearance with { Icon = toolbar.Appearance.Icon | IconResource.PlugIn(plugIn) } })
        let macros = Macros(toolbars.Bind(static toolbar => toolbar.Groups) + declared.Extensions.Bind(static menu => menu.Groups) + declared.Menus.Bind(static menu => menu.Groups))
        let arts = toSeq((toolbars.Choose(static toolbar => toolbar.Appearance.Icon) + macros.Choose(static held => held.Appearance.Icon)).DistinctBy(art => IconId(file, art)))
        from elements in (
                arts.Traverse(art => Icon(file, platform, art)).As(),
                toolbars.Traverse(toolbar => Bar(file, text, toolbar)).As().Bind(Unique),
                Unique(groups.Map(toolbarGroup => Group(file, text, toolbarGroup))),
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

    private static Fin<Seq<XElement>> Unique(Seq<XElement> elements) =>
        toSeq(elements.GroupBy(static element => element.Attribute("guid")?.Value, StringComparer.Ordinal)).Traverse(static held => held.Distinct<XElement>(XNode.EqualityComparer).ToArray() switch {
            [var only] => (Fin<XElement>)only,
            var repeated => Fault.Of(RuiReason.Repeated, repeated[0].Elements("text").First().Value),
        }).As();

    private static Fin<Unit> Commanded(Seq<PlugInCommand> registered, Seq<(Option<Macro> Macro, CommandAppearance Appearance)> macros) =>
        toSeq(macros.Choose(static held => held.Macro.Bind(static macro => macro.Registered)).DistinctBy(static command => command.EnglishName, StringComparer.Ordinal))
            .Traverse(command => Fault.Unless(registered.Exists(own => string.Equals(own.EnglishName, command.EnglishName, StringComparison.Ordinal)), RuiReason.Unregistered, command.EnglishName))
            .As().Map(static _ => unit);

    private static RuiPlatforms Targeted(Assembly plugIn) =>
        toSeq(RuiPlatforms.Items).Filter(platform => platform != RuiPlatforms.Both && plugIn.GetCustomAttributes<SupportedOSPlatformAttribute>()
            .Any(supported => supported.PlatformName.StartsWith(platform.PlatformName, StringComparison.OrdinalIgnoreCase))) switch {
            [var only] => only,
            _ => RuiPlatforms.Both,
        };

    // --- [REACH]

    private static Seq<ToolbarRow> Reached(Seq<ToolbarRow> toolbars) =>
        toolbars.Bind(static toolbar => toSeq(SuperEnumerable.TraverseDepthFirst(toolbar, static held => held.Groups.Flatten().Choose(Linked))));

    private static Option<ToolbarRow> Linked(Command<Macro> command) =>
        command.Switch(
            run: static _ => Option<ToolbarRow>.None,
            choice: static choice => Some(new ToolbarRow(choice.Appearance with { Display = None }, Seq(choice.Members.Map(static member => (Command<Macro>)member)))),
            menu: static menu => Some(new ToolbarRow(menu.Appearance with { Display = None }, menu.Groups)));

    private static (CommandAppearance Appearance, Option<Command<Macro>.Run> Pressed) Press(Command<Macro> command) =>
        command.Switch(
            run: static run => (run.Appearance, Some(run)),
            choice: static choice => (choice.Appearance, choice.Members.Head),
            menu: static menu => (menu.Appearance, menu.Primary));

    private static Seq<(Option<Macro> Macro, CommandAppearance Appearance)> Macros(Seq<Seq<Command<Macro>>> groups) =>
        toSeq(groups.Flatten().SelectMany(static root => SuperEnumerable.TraverseDepthFirst(root, static command => command.Switch(
            run: static _ => Seq<Command<Macro>>(),
            choice: static choice => choice.Members.Map<Command<Macro>>(static member => member),
            menu: static menu => menu.Groups.Flatten())))
            .SelectMany(static command => Press(command) switch {
                var (appearance, pressed) => (pressed.Map(static run => run.Invoke), appearance).Cons(pressed.Bind(static run => run.Alternate).Map(static alternate => (Some(alternate.Invoke), alternate.Appearance)).ToSeq()),
            }));

    // --- [IDENTIFIERS]

    private static Guid BarId(Guid file, ToolbarRow toolbar) => Uuid.NewNameBased(file, $"tool_bar/{toolbar.Appearance.Name}");

    private static Guid MacroId(Guid file, Option<Macro> macro, CommandAppearance appearance) => Uuid.NewNameBased(file, $"macro_item/{appearance.Name}/{macro.Map(static held => held.Text).IfNone("")}");

    private static Guid IconId(Guid file, IconResource art) => Uuid.NewNameBased(file, $"icon/{art.Assembly.GetName().Name}/{art.Id}");

    // --- [ELEMENTS]

    private static Seq<XAttribute> Platforms(RuiPlatforms platforms) =>
        platforms == RuiPlatforms.Both ? Seq<XAttribute>() : Seq(new XAttribute("platforms", platforms.Key));

    private static RuiPlatforms Within(RuiPlatforms scope, RuiPlatforms own) => scope == RuiPlatforms.Both ? own : scope;

    private static XElement Group(Guid file, Translations text, ToolbarGroupRow group) =>
        (Id: Toolbars.GroupId(file, group), Tabs: toSeq(group.Tabs)) switch {
            var (id, tabs) => new("tool_bar_group",
                new XAttribute("guid", id),
                new XAttribute("dock_bar_guid64", Uuid.NewNameBased(id, "dock_bar")),
                Platforms(group.Appearance.Platforms),
                new XAttribute("hide_single_tab", group.HideSingleTab),
                group.Selected.Bind(selected => tabs.Map(static (tab, index) => (tab, index)).Find(held => BarId(file, held.tab.Toolbar) == BarId(file, selected)))
                    .Map(held => new XAttribute("active_tool_bar_group", Toolbars.ItemId(id, "tool_bar_group_item", held.index))).ToSeq(),
                text.Of("text", group.Appearance.Caption),
                new XElement("dock_bar_info",
                    new XAttribute("visible", group.Visible),
                    new XAttribute("floating", group.Placement is ToolbarPlacement.Floating),
                    new XAttribute("dock_location_u", group.Placement.Side.Site),
                    new XAttribute("dock_location", group.Placement.Side.Key),
                    (group.Placement as ToolbarPlacement.Floating)?.Bounds.ToSeq().Bind(static bounds => Seq(
                        new XAttribute("float_point", string.Create(CultureInfo.InvariantCulture, $"{bounds.X},{bounds.Y}")),
                        new XAttribute("float_size", string.Create(CultureInfo.InvariantCulture, $"{bounds.Width},{bounds.Height}"))))),
                tabs.Map((tab, index) => new XElement("tool_bar_group_item",
                    new XAttribute("guid", Toolbars.ItemId(id, "tool_bar_group_item", index)),
                    Platforms(tab.Toolbar.Appearance.Platforms),
                    text.Of("text", tab.Toolbar.Appearance.Caption),
                    tab.Sidebar.Map(sidebar => new XElement("sidebar", Toolbars.GroupId(file, sidebar))).ToSeq(),
                    new XElement("tool_bar_id", BarId(file, tab.Toolbar))))),
        };

    private static Fin<XElement> Bar(Guid file, Translations text, ToolbarRow toolbar) =>
        from groups in toolbar.Groups.Traverse(cluster => cluster.Traverse(command => Button(file, text, command)).As()).As()
        let id = BarId(file, toolbar)
        select new XElement("tool_bar",
            new XAttribute("guid", id),
            Bitmap(file, toolbar.Appearance).ToSeq(),
            Platforms(toolbar.Appearance.Platforms),
            toolbar.Appearance.Display.Map(static display => new XAttribute("item_display_style", display.Key)).ToSeq(),
            text.Of("text", toolbar.Appearance.Caption),
            groups.Intersperse(Seq(Spacer)).Flatten().Map((item, index) => item(Toolbars.ItemId(id, "tool_bar_item", index))));

    private static Fin<Func<Guid, XElement>> Button(Guid file, Translations text, Command<Macro> command) =>
        Press(command) switch {
            var (appearance, pressed) => Fault.Unless(command.Enabled.IsNone && (pressed.ToSeq() + pressed.Bind(static run => run.Alternate).ToSeq()).ForAll(static run => run.Enabled.IsNone && run.Marked.IsNone), RuiReason.Unsupported, appearance.Name)
                .Map(_ => (Func<Guid, XElement>)(id => new XElement("tool_bar_item",
                    new XAttribute("guid", id),
                    appearance.Presented.ToSeq().Bind(static display => Seq(new XAttribute("button_display_mode", display.Key), new XAttribute("display_style_from_parent", bool.FalseString))),
                    Platforms(appearance.Platforms),
                    text.Of("text", appearance.Caption),
                    new XElement("left_macro_id", MacroId(file, pressed.Map(static run => run.Invoke), appearance)),
                    pressed.Bind(static run => run.Alternate).Map(alternate => new XElement("right_macro_id", MacroId(file, alternate.Invoke, alternate.Appearance))).ToSeq(),
                    Linked(command).Map(bar => new XElement("link", new XAttribute("style", command is Command<Macro>.Choice ? "float_to_top" : "normal"), BarId(file, bar))).ToSeq()))),
        };

    private static XElement Spacer(Guid id) => new("tool_bar_item", new XAttribute("guid", id), new XAttribute("button_style", "spacer"));

    private static XElement MacroItem(Guid file, Translations text, Option<Macro> macro, CommandAppearance appearance) =>
        new("macro_item",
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

    private static Option<XAttribute> Bitmap(Guid file, CommandAppearance appearance) =>
        appearance.Icon.Map(art => new XAttribute("bitmap_id", IconId(file, art)));

    private static Fin<XElement> Icon(Guid file, RuiPlatforms platform, IconResource art) =>
        from drawn in (Embedded(art.Assembly, Variant(art.Id, platform.ResourceSuffix)) | Embedded(art.Assembly, art.Id)).ToFin(Fault.Of(RuiReason.Missing, art.Id))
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

    private static XElement Extended(Guid file, Translations text, Seq<MenuExtension> extensions) =>
        new("menu", new XAttribute("guid", Toolbars.ExtensionsId(file)),
            from extension in extensions
            from entry in Toolbars.Entries(file, extension)
            select Entry(file, text, entry, Some(extension.Text), extension.Platforms));

    private static XElement Menu(Guid file, Translations text, Command<Macro>.Menu menu) =>
        new("menu", new XAttribute("guid", Toolbars.MenuId(file, menu)), Platforms(menu.Appearance.Platforms), text.Of("text", menu.Appearance.Caption),
            Toolbars.Entries(file, menu).Map(entry => Entry(file, text, entry, None, RuiPlatforms.Both)));

    private static XElement Entry(Guid file, Translations text, MenuEntry entry, Option<string> path, RuiPlatforms scope) =>
        entry.Switch(
            (File: file, Text: text, Placed: path.Map(static held => new XAttribute("ExtendRhinoMenu", held)).ToSeq(), Scope: scope),
            separator: static (at, separator) => new XElement("menu_item", new XAttribute("guid", separator.Id), at.Placed, Platforms(at.Scope), new XAttribute("item_type", "separator")),
            item: static (at, item) => new XElement("menu_item",
                new XAttribute("guid", item.Id),
                at.Placed,
                Platforms(Within(at.Scope, item.Run.Appearance.Platforms)),
                item.Run.Marked.Map(_ => new XAttribute("item_type", item.Mark.Key)).ToSeq(),
                item.Run.Enabled.IsSome || item.Run.Marked.IsSome ? Seq(new XAttribute("DemandLoadUpdatePlugIn", value: true)) : Seq<XAttribute>(),
                at.Text.Of("text", item.Run.Appearance.Caption),
                new XElement("macro_id", MacroId(at.File, item.Run.Invoke, item.Run.Appearance))),
            submenu: static (at, submenu) => new XElement("menu",
                new XAttribute("guid", submenu.Id),
                at.Placed,
                Platforms(Within(at.Scope, submenu.Menu.Appearance.Platforms)),
                at.Text.Of("text", submenu.Menu.Appearance.Caption),
                submenu.Children.Map(child => Entry(at.File, at.Text, child, None, RuiPlatforms.Both))));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Program {
    public static int Main(string[] args) =>
        args is [var project, var plugIn, var rui, var references]
            ? Reported(project, Try.lift(() => PlugInContext.Of(toSeq(File.ReadAllLines(references))).Run(plugIn, rui)).Run()
                .IfFail(error => Seq(RuiFiles.Diagnostic(Fault.Of(RuiReason.Unloadable, Path.GetFileName(plugIn), inner: error)))))
            : Reported(AppDomain.CurrentDomain.FriendlyName, Seq(RuiFiles.Diagnostic(Fault.Of(RuiReason.Malformed, string.Join(' ', args)))));

    private static int Reported(string origin, Seq<(string Code, string Message)> found) =>
        found.Traverse(diagnostic => IO.lift(() => Console.Error.WriteLine($"{origin} : error {diagnostic.Code} : {diagnostic.Message}"))).As()
            .Map(_ => found.IsEmpty ? 0 : 1)
            .Run();
}
