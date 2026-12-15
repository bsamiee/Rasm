using System.Globalization;
using System.Reflection;
using System.Runtime.Loader;
using System.Runtime.Versioning;
using System.Text;
using System.Xml;
using System.Xml.Linq;
using LanguageExt.ClassInstances;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.FileIO;
using SuperLinq;
using UUIDNext;

namespace Rasm.Rhino.Rui;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Translations(Seq<(XName Locale, HashMap<EqStringOrdinal, string, string> Rows)> Tables) {

    // --- [LOCALIZATION]

    private static readonly int s_english = CultureInfo.GetCultureInfo("en-US").LCID;
    private static readonly XName s_source = Locale(s_english);

    public XElement Of(string name, string english)
        => new(name, new XElement(s_source, english), Tables.Choose(table => table.Rows.Find(english).Map(local => new XElement(table.Locale, local))));

    private static XName Locale(int lcid) => string.Create(CultureInfo.InvariantCulture, $"locale_{lcid}");

    // --- [RESOURCES]

    public static Translations Read(Assembly plugIn)
        => new([.. toSeq(plugIn.GetManifestResourceNames())
            .Filter(static name => name.Contains(".Localization.", StringComparison.Ordinal) && name.EndsWith(".xml", StringComparison.OrdinalIgnoreCase))
            .Choose(name => from lcid in Culture(Path.GetExtension(Path.GetFileNameWithoutExtension(name)).TrimStart('.'))
                            where lcid != s_english
                            from rows in Rows(plugIn, name)
                            select (Lcid: lcid, Rows: rows))
            .GroupBy(static entry => entry.Lcid)
            .OrderBy(static locale => locale.Key)
            .Select(static locale => (Locale(locale.Key), HashMap<EqStringOrdinal, string, string>().TryAddRange(locale.SelectMany(static entry => entry.Rows)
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

internal sealed record RuiDocument(Guid File, Translations Text, HostPlatforms Target, Option<IconResource> DefaultIcon) {

    // --- [DEFINITIONS]

    private static readonly Seq<string> s_ignored = ["mac", "win", "linux"];

    private static readonly XmlWriterSettings s_settings = new() { Encoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false), OmitXmlDeclaration = true, Indent = true };

    private static readonly Seq<(Type Contract, Func<object?, Option<PlugInDefinition>> Read)> s_definitions = [
        (typeof(IDefined<PlugInDefinition>), static held => held is PlugInDefinition direct ? Some(direct) : None),
        (typeof(IDefined<RendererDefinition>), static held => held is RendererDefinition rendering ? Some(rendering.PlugIn) : None),
        (typeof(IDefined<FileDefinition<FileReadOptions>>), static held => held is FileDefinition<FileReadOptions> reading ? Some(reading.PlugIn) : None),
        (typeof(IDefined<FileDefinition<FileWriteOptions>>), static held => held is FileDefinition<FileWriteOptions> writing ? Some(writing.PlugIn) : None),
        (typeof(IDefined<DigitizerDefinition>), static held => held is DigitizerDefinition digitizing ? Some(digitizing.PlugIn) : None),
    ];

    // --- [IDENTIFIERS]

    public Guid ToolbarId(Toolbar toolbar, HostPlatforms scope)
        => scope == toolbar.Presentation.Platforms ? toolbar.Id(File) : Uuid.NewNameBased(toolbar.Id(File), scope.Key);

    public Guid MacroId(Option<Macro> macro, Presentation presentation)
        => Uuid.NewNameBased(File, $"macro_item/{presentation.Name}/{macro.Map(static held => held.Text).IfNone("")}");

    public Guid IconId(IconResource icon)
        => icon switch {
            IconResource.Embedded { Assembly: var assembly, Id: var id } => Uuid.NewNameBased(File, $"icon/{assembly.GetName().Name}/{id}"),
            IconResource.Host { Id: var id } => Uuid.NewNameBased(File, $"icon/{id:D}"),
        };

    // --- [FILES]

    public static IO<Unit> Write(FilePath plugIn, FilePath rui)
        => from named in IO.lift(() => Fault.Unless(
               !s_ignored.Exists(suffix => Path.GetFileNameWithoutExtension(plugIn.To()).EndsWith(suffix, StringComparison.OrdinalIgnoreCase)), RuiReason.Ignored, Path.GetFileName(plugIn.To())))
           from loaded in IO.lift(() => Loaded(plugIn))
           from document in IO.lift(loaded.Definition.Bind(static definition => definition.Toolbars.Map(declared => (Declared: declared, definition.Commands)))
               .Traverse(held => Of(loaded.PlugIn, held.Declared, held.Commands)).As())
           from written in document.Match(
               Some: held => FilePublication.Write(rui, stream => use(() => XmlWriter.Create(stream, s_settings)).Bind(writer => IO.lift(() => held.Save(writer))).Bracket()),
               None: () => IO.lift(() => File.Delete(rui)).Catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(unit)).As())
           select written;

    private static Fin<(Assembly PlugIn, Option<PlugInDefinition> Definition)> Loaded(FilePath plugIn)
        => (from loaded in Try.lift(() => (AssemblyLoadContext.GetLoadContext(typeof(RuiDocument).Assembly) ?? AssemblyLoadContext.Default).LoadFromAssemblyPath(plugIn)).Run()
            from definition in Try.lift(() => Declared(loaded)).Run()
            select (loaded, definition))
        .MapFail(error => error.IsType<Fault<RuiReason>>() ? error : Fault.Of(RuiReason.Unloadable, Path.GetFileName(plugIn.To()), inner: error));

    private static Fin<Option<PlugInDefinition>> Declared(Assembly plugIn)
        => (from type in plugIn.GetTypes()
            where !type.IsInterface && !type.ContainsGenericParameters
            from row in s_definitions
            where row.Contract.IsAssignableFrom(type)
            from getter in type.GetInterfaceMap(row.Contract).TargetMethods
            select (Getter: getter, row.Read)).DistinctBy(static held => (held.Getter.DeclaringType, held.Getter.MetadataToken)).ToArray() switch {
                [] => Option<PlugInDefinition>.None,
                [var only] => only.Read(only.Getter.Invoke(obj: null, parameters: null)).ToFin(Fault.Of(RuiReason.Unloadable, only.Getter.DeclaringType)).Map(static definition => Some(definition)),
                var getters => Fault.Of(RuiReason.Ambiguous, toSeq(getters).Map(static held => held.Getter.DeclaringType?.FullName)),
            };

    // --- [DOCUMENTS]

    public static Fin<XDocument> Of(Assembly plugIn, RuiFile declared, Seq<CommandDefinition> registered)
        => from file in Conversions.Identified(plugIn).MapFail(error => Fault.Of(RuiReason.Unidentified, plugIn.GetName().Name, inner: error))
           let document = new RuiDocument(file, Translations.Read(plugIn), Targeted(plugIn), IconResource.PlugIn(plugIn))
           let containers = Containers(declared.Containers)
           let tabs = containers.Bind(held => held.Tabs.Map(tab => (Id: held.Container.TabId(file, tab.Index), tab.Toolbar, tab.Scope)))
           let copies = toSeq(tabs.GroupBy(tab => document.ToolbarId(tab.Toolbar, tab.Scope)).SelectMany(static held =>
               held.DistinctBy(static tab => tab.Id).Skip(1).Select(tab => (Tab: tab.Id, Copy: Uuid.NewNameBased(held.Key, tab.Id.ToString("D")), tab.Toolbar, tab.Scope))))
           let copied = toHashMap(copies.Map(static held => (held.Tab, held.Copy)))
           let toolbars = Reached(declared.Toolbars.Map(static toolbar => (Toolbar: toolbar, Scope: toolbar.Presentation.Platforms)) + tabs.Map(static tab => (tab.Toolbar, tab.Scope)))
           let macros = Macros(toolbars.Bind(static held => held.Toolbar.Groups) + declared.Extensions.Bind(static extension => extension.Groups) + declared.Menus.Bind(static menu => menu.Groups))
           let icons = toSeq((toolbars.Choose(held => held.Toolbar.Presentation.Icon || document.DefaultIcon) + macros.Choose(static held => held.Presentation.Icon)).DistinctBy(document.IconId))
           from elements in (
                   icons.Traverse(icon => ToolbarElements.Icon(document, icon)).As(),
                   (toolbars.Map(held => (Id: document.ToolbarId(held.Toolbar, held.Scope), held.Toolbar, held.Scope)) + copies.Map(static held => (Id: held.Copy, held.Toolbar, held.Scope)))
                       .Traverse(held => ToolbarElements.Toolbar(document, held.Id, held.Toolbar, held.Scope)).As().Bind(Unique),
                   Unique(containers.Map(held => ToolbarElements.Container(document, held.Container, held.Tabs, copied))),
                   Unique(macros.Map(held => MenuElements.MacroItem(document, held.Macro, held.Presentation))),
                   (Optional(declared.Extensions).Filter(static extensions => !extensions.IsEmpty).Traverse(extensions => MenuElements.Extended(document, extensions)).As(),
                       declared.Menus.Traverse(menu => MenuElements.Menu(document, menu)).As(),
                       MenuElements.Checked(registered, macros))
                       .Apply(static (extended, menus, _) => (Extended: extended, Menus: menus)).As())
               .Apply(static (icons, bars, groups, scripts, menus) => (Icons: icons, Toolbars: bars, Containers: groups, Macros: scripts, Menus: menus)).As()
           select new XDocument(new XElement("RhinoUI",
               new XAttribute("major_ver", 5), new XAttribute("minor_ver", 0), new XAttribute("guid", file), new XAttribute("plug_in_guid", file),
               new XElement("extend_rhino_menus", elements.Menus.Extended.ToSeq()),
               new XElement("menus", elements.Menus.Menus),
               new XElement("tool_bar_groups", elements.Containers),
               new XElement("tool_bars", elements.Toolbars),
               new XElement("macros", elements.Macros),
               new XElement("icons", elements.Icons),
               new XElement("bitmaps")));

    private static Fin<Seq<XElement>> Unique(Seq<XElement> elements)
        => toSeq(elements.GroupBy(static element => element.Attribute("guid")?.Value, StringComparer.Ordinal)).Traverse(static held => held.Distinct<XElement>(XNode.EqualityComparer).ToArray() switch {
            [var only] => (Fin<XElement>)only,
            var repeated => Fault.Of(RuiReason.Repeated, repeated[0].Elements("text").First().Value),
        }).As();

    private static HostPlatforms Targeted(Assembly plugIn)
        => toSeq(HostPlatforms.Items).Filter(platform => platform != HostPlatforms.All && plugIn.GetCustomAttributes<SupportedOSPlatformAttribute>()
            .Any(supported => supported.PlatformName.StartsWith(platform.PlatformName, StringComparison.OrdinalIgnoreCase))) is [var only] ? only : HostPlatforms.All;

    // --- [REACH]

    private static Seq<(ToolbarContainer Container, HostPlatforms Scope, Seq<RuiTab> Tabs)> Containers(Seq<ToolbarContainer> declared)
        => toSeq(declared.SelectMany(static root => SuperEnumerable.TraverseDepthFirst(Scoped(root, root.Presentation.Platforms),
                static held => held.Tabs.Choose(static tab => tab.Sidebar).Map(static sidebar => Scoped(sidebar.Container, sidebar.Scope))))
            .Where(static held => !held.Tabs.IsEmpty)
            .GroupBy(static held => held.Container, ReferenceEqualityComparer.Instance)
            .Select(static rows => rows.Aggregate(static (first, next) => first.Scope == next.Scope ? first : Scoped(first.Container, HostPlatforms.All))));

    private static (ToolbarContainer Container, HostPlatforms Scope, Seq<RuiTab> Tabs) Scoped(ToolbarContainer owner, HostPlatforms allowed)
        => (owner, allowed, (
            from held in toSeq(owner.Tabs).Map(static (tab, index) => (Tab: tab, Index: index))
            from scope in held.Tab.Toolbar.Presentation.Platforms.Within(allowed).ToSeq()
            let sidebar = from row in held.Tab.Sidebar
                          from platform in row.Presentation.Platforms.Within(scope)
                          where toSeq(row.Tabs).Exists(tab => tab.Toolbar.Presentation.Platforms.Within(platform).IsSome)
                          select (Container: row, Scope: platform)
            select new RuiTab(held.Tab.Toolbar, scope, held.Index, sidebar)).Strict());

    private static Seq<(Toolbar Toolbar, HostPlatforms Scope)> Reached(Seq<(Toolbar Toolbar, HostPlatforms Scope)> toolbars)
        => toolbars.Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static held => held.Toolbar.Groups.Flatten().Choose(item =>
            from flyout in ToolbarElements.Flyout(item)
            from scope in flyout.Toolbar.Presentation.Platforms.Within(held.Scope)
            select (flyout.Toolbar, scope)))));

    private static Seq<(Option<Macro> Macro, Presentation Presentation)> Macros(Seq<Seq<CommandItem<Macro>>> groups)
        => toSeq(groups.Flatten().SelectMany(static root => SuperEnumerable.TraverseDepthFirst(root, static item => item switch {
            CommandItem<Macro>.Choice { Members: var members } => members.Map<CommandItem<Macro>>(static member => member),
            CommandItem<Macro>.Menu { Groups: var inner } => inner.Flatten(),
            CommandItem<Macro>.Run or CommandItem<Macro>.Link => Seq<CommandItem<Macro>>(),
        }))
            .SelectMany(static item =>
                from scope in toSeq(HostPlatforms.Items).Choose(platform => item.Presentation.Platforms.Within(platform)).Distinct()
                let pressed = ToolbarElements.Press(item, scope)
                from binding in (pressed.Map(static run => run.Action), item.Presentation)
                    .Cons(pressed.Bind(static run => run.Alternate).Map(static alternate => (Some(alternate.Action), alternate.Presentation)).ToSeq())
                select binding));
}
