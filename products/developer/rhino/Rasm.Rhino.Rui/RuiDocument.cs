using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Runtime.Loader;
using System.Runtime.Versioning;
using System.Text;
using System.Xml;
using System.Xml.Linq;
using LanguageExt.ClassInstances;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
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

    private static readonly int s_english = CultureInfo.GetCultureInfo("en-US", predefinedOnly: true).LCID;
    private static readonly XName s_source = Locale(s_english);

    public XElement Of(string name, string english) => new(name, new XElement(s_source, english), Tables.Choose(table => table.Rows.Find(english).Map(local => new XElement(table.Locale, local))));

    private static XName Locale(int lcid) => string.Create(CultureInfo.InvariantCulture, $"locale_{lcid}");

    // --- [RESOURCES]

    public static Translations Read(Assembly plugIn)
        => new([
            .. from name in plugIn.GetManifestResourceNames()
               where name.Contains(".Localization.", StringComparison.Ordinal) && name.EndsWith(".xml", StringComparison.OrdinalIgnoreCase)
               let segment = Path.GetExtension(Path.GetFileNameWithoutExtension(name)).TrimStart('.')
               from lcid in Try.lift(() => CultureInfo.GetCultureInfo(int.TryParse(segment, NumberStyles.None, CultureInfo.InvariantCulture, out int id)
                   ? id : CultureInfo.GetCultureInfo(segment, predefinedOnly: true).LCID).LCID).Run().ToOption().ToSeq()
               where lcid != CultureInfo.InvariantCulture.LCID && lcid != s_english
               from stream in Optional(plugIn.GetManifestResourceStream(name)).ToSeq()
               from row in SuperEnumerable.Using(() => stream, static owned => XDocument.Load(owned).Descendants("RMASTRING"))
               from english in Optional(row.Attribute("English")?.Value).ToSeq()
               from local in Optional(row.Attribute("Localized")?.Value).ToSeq()
               let parts = english.Split("[[", 2)
               group (Key: parts[0], Contextual: parts.Length > 1, Local: local) by lcid into locale
               orderby locale.Key
               select (Locale(locale.Key), HashMap<EqStringOrdinal, string, string>().TryAddRange(
                   locale.OrderBy(static row => row.Contextual).Select(static row => (row.Key, row.Local)))),
        ]);
}

internal sealed record RuiScript(Guid Id, Option<string> Text, Option<Macro> Macro, CommandPresentation Presentation);

internal sealed record RuiElement(XElement Element, Seq<RuiScript> Scripts, Seq<IconResource> Art);

internal sealed record RuiDocument(Guid Id, Translations Text, HostPlatforms Target, Option<IconResource> DefaultIcon) {

    // --- [IDENTIFIERS]

    public Guid ToolbarId(ToolbarDefinition toolbar, HostPlatforms scope) => scope == toolbar.Presentation.Platforms ? toolbar.Id(Id) : Uuid.NewNameBased(toolbar.Id(Id), scope.Key);

    public Fin<RuiScript> Script(Option<Macro> macro, CommandPresentation presentation)
        => macro.Traverse(static held => held.Text).As().Map(text => new RuiScript(
            Uuid.NewNameBased(Id, "macro_item/" + string.Concat(
                Seq<Option<string>>(presentation.Name, text, presentation.Caption, presentation.Help.Map(static help => "/" + help),
                    presentation.Icon.Map(icon => IconId(icon).ToString("D")), presentation.Platforms.Key)
                .Map(static part => part.Match(static field => string.Create(CultureInfo.InvariantCulture, $"{field.Length}:{field}"), static () => "0:")))),
            text, macro, presentation));

    public Guid IconId(IconResource icon)
        => icon switch {
            IconResource.Embedded { Assembly: var assembly, Id: var id } => Uuid.NewNameBased(Id, $"icon/{assembly.GetName().Name}/{id}"),
            IconResource.Host { Id: var id } => Uuid.NewNameBased(Id, $"icon/{id:D}"),
        };

    // --- [FILES]

    private static readonly Seq<string> s_ignored = ["mac", "win", "linux"];

    private static readonly XmlWriterSettings s_settings =
        new() { Encoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false), OmitXmlDeclaration = true, Indent = true, Async = true };

    private static readonly Seq<(Type Contract, Func<object?, Option<PlugInDefinition>> Read)> s_definitions = [
        Defining<PlugInDefinition>(static definition => definition),
        Defining<RendererDefinition>(static definition => definition.PlugIn),
        Defining<FileDefinition<FileReadOptions>>(static definition => definition.PlugIn),
        Defining<FileDefinition<FileWriteOptions>>(static definition => definition.PlugIn),
        Defining<DigitizerDefinition>(static definition => definition.PlugIn),
    ];

    public static IO<Unit> Write(FilePath plugIn, FilePath rui)
        => from named in IO.lift(() => Fault.Unless(
               !s_ignored.Exists(suffix
                   => Path.GetFileNameWithoutExtension(plugIn.To()).EndsWith(suffix, StringComparison.OrdinalIgnoreCase)), RuiReason.Ignored, Path.GetFileName(plugIn.To())))
           from loaded in IO.lift(() => Loaded(plugIn))
           from document in IO.lift(loaded.Definition.Bind(static definition => definition.Toolbars.Map(declared => (Declared: declared, definition.Commands)))
               .Traverse(held => Of(loaded.PlugIn, held.Declared, held.Commands)).As())
           from written in document
               .Map(held => FilePublication.Write(rui, stream
                   => use(() => XmlWriter.Create(stream, s_settings)).Bind(writer => IO.liftAsync(env => held.SaveAsync(writer, env.Token).ToUnit())).Bracket()))
               .IfNone(() => IO.lift(() => File.Delete(rui.To())).Catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(unit)))
           select written;

    private static Fin<(Assembly PlugIn, Option<PlugInDefinition> Definition)> Loaded(FilePath plugIn)
        => (from loaded in Try.lift(() => (AssemblyLoadContext.GetLoadContext(typeof(RuiDocument).Assembly) ?? AssemblyLoadContext.Default).LoadFromAssemblyPath(plugIn.To())).Run()
            from definition in Try.lift(() => Declared(loaded)).Run()
            select (loaded, definition))
        .MapFail(error => error.IsType<Fault<RuiReason>>() ? error : Fault.Of(RuiReason.Unloadable, Path.GetFileName(plugIn.To()), inner: error));

    private static (Type Contract, Func<object?, Option<PlugInDefinition>> Read) Defining<TDefinition>(Func<TDefinition, PlugInDefinition> plugIn)
        => (typeof(IDefined<TDefinition>), held => held is TDefinition definition ? Some(plugIn(definition)) : None);

    private static Fin<Option<PlugInDefinition>> Declared(Assembly plugIn)
        => (from type in plugIn.GetTypes()
            where !type.IsInterface && !type.ContainsGenericParameters
            from row in s_definitions
            where row.Contract.IsAssignableFrom(type)
            from getter in type.GetInterfaceMap(row.Contract).TargetMethods
            select (Getter: getter, row.Read)).DistinctBy(static held => (held.Getter.DeclaringType, held.Getter.MetadataToken)).ToArray() switch {
                [] => Option<PlugInDefinition>.None,
                [var only] => only.Read(only.Getter.Invoke(obj: null, parameters: null)).ToFin(Fault.Of(RuiReason.Unloadable, only.Getter.DeclaringType)).Map(static definition
                    => Some(definition)),
                var getters => Fault.Of(RuiReason.Ambiguous, toSeq(getters).Map(static held => held.Getter.DeclaringType?.FullName)),
            };

    // --- [DOCUMENTS]

    public static Fin<XDocument> Of(Assembly plugIn, RuiFile declared, Seq<CommandDefinition> registered)
        => from file in Conversions.Identified(plugIn).MapFail(error => Fault.Of(RuiReason.Unidentified, plugIn.GetName().Name, inner: error))
           let target = ToolbarElements.Hosts.Filter(platform => plugIn.GetCustomAttributes<SupportedOSPlatformAttribute>()
               .Any(supported => supported.PlatformName.StartsWith(platform.PlatformName, StringComparison.OrdinalIgnoreCase))) is [var only] ? only : HostPlatforms.All
           let document = new RuiDocument(file, Translations.Read(plugIn), target, IconResource.PlugIn(plugIn))
           let containers = Containers(file, declared.Containers).Strict()
           let tabs = containers.Bind(static held => held.Tabs.Map(static tab => (tab.Id, tab.Tab.Toolbar, tab.Scope))).Strict()
           from identified in Fault.Unless(tabs.ForAll(static tab => tab.Id != Guid.Empty), RhinoReason.Invalid, nameof(ToolbarTab.Identity))
           let repeated = toSeq(tabs.GroupBy(static tab => tab.Id)).Find(static rows => rows.Skip(1).Any())
           from distinct in Fault.Unless(repeated.IsNone, RuiReason.Repeated, repeated.Map(static rows => rows.Key))
           let copies = toSeq(tabs.GroupBy(tab => document.ToolbarId(tab.Toolbar, tab.Scope)).SelectMany(static held =>
               held.Skip(1).Select(tab => (Tab: tab.Id, Copy: Uuid.NewNameBased(held.Key, tab.Id.ToString("D")), tab.Toolbar, tab.Scope))))
           let copied = toHashMap(copies.Map(static held => (held.Tab, held.Copy)))
           let roots = (declared.Toolbars.Map(static toolbar => (Toolbar: toolbar, Scope: toolbar.Presentation.Platforms))
               + tabs.Map(static tab => (tab.Toolbar, tab.Scope))).Distinct()
               .Map(held => (Id: document.ToolbarId(held.Toolbar, held.Scope), held.Toolbar, held.Scope)).Strict()
           let toolbars = Reached(roots).Map(static held => (held.Id, Owner: held.Id, held.Toolbar, held.Scope))
               + copies.Map(held => (Id: held.Copy, Owner: document.ToolbarId(held.Toolbar, held.Scope), held.Toolbar, held.Scope))
           from layout in (
               toolbars.Traverse(held => ToolbarElements.Toolbar(document, held.Id, held.Owner, held.Toolbar, held.Scope)).As(),
               Optional(declared.Extensions).Filter(static extensions => !extensions.IsEmpty).Traverse(extensions => MenuElements.Extended(document, extensions)).As(),
               declared.Menus.Traverse(menu => MenuElements.Menu(document, menu)).As())
               .Apply(static (bars, extended, menus) => (Bars: bars, Extended: extended, Menus: menus)).As()
           let rows = (layout.Bars + layout.Extended.ToSeq() + layout.Menus.Somes()).Strict()
           let scripts = rows.Bind(static row => row.Scripts).Strict()
           from checkedScripts in MenuElements.Checked(registered, scripts)
           let art = toSeq((rows.Bind(static row => row.Art) + scripts.Choose(static script => script.Presentation.Icon)).DistinctBy(document.IconId))
           from elements in (
               art.Traverse(icon => ToolbarElements.Icon(document, icon)).As(),
               Unique(layout.Bars.Map(static row => row.Element)),
               Unique(containers.Map(held => ToolbarElements.Container(document, held.Container, held.Tabs, copied))),
               Unique(scripts.Distinct().Map(script => MenuElements.MacroItem(document, script))),
               Unique(layout.Menus.Somes().Map(static row => row.Element)))
               .Apply(static (icons, bars, groups, macros, menus) => (Icons: icons, Bars: bars, Groups: groups, Macros: macros, Menus: menus)).As()
           select new XDocument(new XElement("RhinoUI",
               new XAttribute("major_ver", 5), new XAttribute("minor_ver", 0), new XAttribute("guid", file), new XAttribute("plug_in_guid", file),
               new XElement("extend_rhino_menus", layout.Extended.Map(static row => row.Element).ToSeq()),
               new XElement("menus", elements.Menus),
               new XElement("tool_bar_groups", elements.Groups),
               new XElement("tool_bars", elements.Bars),
               new XElement("macros", elements.Macros),
               new XElement("icons", elements.Icons),
               new XElement("bitmaps")));

    private static Fin<Seq<XElement>> Unique(Seq<XElement> elements)
        => toSeq(elements.GroupBy(static element => element.Attribute("guid")?.Value, StringComparer.Ordinal)).Traverse(static held
            => held.Distinct<XElement>(XNode.EqualityComparer).ToArray() switch {
                [var only] => (Fin<XElement>)only,
                var repeated => Fault.Of(RuiReason.Repeated, repeated[0].Elements("text").First().Value),
            }).As();

    // --- [REACH]

    private static Seq<(ToolbarContainer Container, HostPlatforms Scope, Seq<RuiTab> Tabs)> Containers(Guid file, Seq<ToolbarContainer> declared)
        => toSeq(declared.SelectMany(root => SuperEnumerable.TraverseDepthFirst(Scoped(file, root, root.Presentation.Platforms),
                held => held.Tabs.Choose(static tab => tab.Sidebar).Map(sidebar => Scoped(file, sidebar.Container, sidebar.Scope))))
            .Where(static held => !held.Tabs.IsEmpty)
            .GroupBy(static held => held.Container, ReferenceEqualityComparer.Instance)
            .Select(rows => rows.DistinctBy(static held => held.Scope).Take(2).ToArray() switch {
                [var only] => only,
                _ => Scoped(file, rows.First().Container, HostPlatforms.All),
            }));

    private static (ToolbarContainer Container, HostPlatforms Scope, Seq<RuiTab> Tabs) Scoped(Guid file, ToolbarContainer owner, HostPlatforms allowed) {
        Guid container = owner.Id(file);
        return (owner, allowed, (
            from held in toSeq(owner.Tabs).Map(static (tab, index) => (Tab: tab, Index: index))
            from scope in Available(held.Tab, allowed).ToSeq()
            let sidebar = from row in held.Tab.Sidebar
                          from platform in row.Presentation.Platforms.Within(scope)
                          where toSeq(row.Tabs).Exists(tab => Available(tab, platform).IsSome)
                          select (Container: row, Scope: platform)
            select new RuiTab(held.Tab.Id(container, held.Index), held.Tab, scope, sidebar)).Strict());
    }

    private static Option<HostPlatforms> Available(ToolbarTab tab, HostPlatforms allowed)
        => tab.Toolbar.Presentation.Platforms.Within(allowed).Filter(scope => ToolbarElements.Reachable(tab.Toolbar, scope));

    private static Seq<(Guid Id, ToolbarDefinition Toolbar, HostPlatforms Scope)> Reached(
        Seq<(Guid Id, ToolbarDefinition Toolbar, HostPlatforms Scope)> toolbars)
        => toolbars.Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static held => ToolbarElements.Slots(held.Toolbar).Choose(slot =>
            from flyout in ToolbarElements.Flyout(slot.Item)
            from scope in flyout.Presentation.Platforms.Within(held.Scope)
            where ToolbarElements.Reachable(flyout, scope)
            select (ToolbarElements.FlyoutId(held.Id, slot.Name, slot.Occurrence), flyout, scope)))));
}
