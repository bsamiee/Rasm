using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Runtime.Loader;
using System.Runtime.Versioning;
using System.Text;
using System.Xml;
using System.Xml.Linq;
using Rasm.Editing;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.Storage.Files;
using SuperLinq;
using UUIDNext;

namespace Rasm.RhinoCommon.PlugIns.Toolbars;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RuiScript(Guid Id, Option<(Macro Macro, string Text)> Command, CommandPresentation Presentation);

internal sealed record RuiElement(XElement Element, HostPlatforms Scope, Seq<RuiScript> Scripts = default, Option<IconResource> Art = default) {
    internal static Seq<HostPlatforms> Hosts { get; } = toSeq(HostPlatforms.Items).Filter(static platform => platform != HostPlatforms.All).Strict();

    internal static HostPlatforms Coverage(IEnumerable<HostPlatforms> platforms) => platforms.Distinct().Take(2).ToArray() is [var only] ? only : HostPlatforms.All;
    internal static XElement Node(string name, Guid id, params object?[] content) => new(name, new XAttribute("guid", id), content);
    internal static Seq<XAttribute> Platforms(HostPlatforms scope) => scope == HostPlatforms.All ? [] : [new XAttribute("platforms", scope.Key)];

    internal static Seq<RuiElement> Separated(Seq<(Guid Gap, Seq<RuiElement> Rows)> sections, Func<Guid, HostPlatforms, XElement> separator) {
        HashMap<Guid, HostPlatforms> gaps = toHashMap(toSeq(
            from platform in Hosts.AsEnumerable()
            from section in sections.Filter(part => part.Rows.Exists(row => row.Scope.Within(platform).IsSome)).Skip(1)
            group platform by section.Gap into gap
            select (gap.Key, Coverage(gap))));
        return sections.Bind(section => gaps.Find(section.Gap).Map(scope => new RuiElement(separator(section.Gap, scope), scope)).ToSeq() + section.Rows).Strict();
    }
}

public sealed class RuiDocument {
    private sealed record Layout(int Index, HostPlatforms Scope, Seq<RuiTab> Tabs);

    private static readonly CultureInfo s_english = CultureInfo.GetCultureInfo("en-US", predefinedOnly: true);
    private static readonly XName s_source = Locale(s_english.LCID);
    private static readonly Seq<string> s_ignored = ["mac", "win", "linux"];

    private static readonly XmlWriterSettings s_settings =
        new() { Encoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false), OmitXmlDeclaration = true, Indent = true, Async = true };

    private readonly Func<string, Seq<(XName Locale, string Text)>> _localized;
    private readonly HostPlatforms _target;

    internal Guid Id { get; }
    internal Option<IconResource> DefaultIcon { get; }

    private RuiDocument(Guid plugInId, Assembly source) {
        Id = plugInId;
        DefaultIcon = IconResource.PlugIn(source);
        _localized = Translations(source);
        _target = RuiElement.Coverage(source.GetCustomAttributes<SupportedOSPlatformAttribute>()
            .SelectMany(os => RuiElement.Hosts.Filter(platform => os.PlatformName.StartsWith(platform.PlatformName, StringComparison.OrdinalIgnoreCase))));
    }

    // --- [LOCALIZATION]

    private static XName Locale(int lcid) => string.Create(CultureInfo.InvariantCulture, $"locale_{lcid}");

    private static Func<string, Seq<(XName Locale, string Text)>> Translations(Assembly source) {
        Messages messages = Messages.Of(source);
        ILookup<string, (XName Locale, string Text)> resources = (
            from name in source.GetManifestResourceNames()
            where name.Contains(".Localization.", StringComparison.Ordinal) && name.EndsWith(".xml", StringComparison.OrdinalIgnoreCase)
            let segment = Path.GetExtension(Path.GetFileNameWithoutExtension(name)).TrimStart('.')
            from culture in Try.lift(() => int.TryParse(segment, NumberStyles.None, CultureInfo.InvariantCulture, out int id)
                ? CultureInfo.GetCultureInfo(id) : CultureInfo.GetCultureInfo(segment, predefinedOnly: true)).Run().ToOption().ToSeq()
            let lcid = culture.LCID
            where lcid != CultureInfo.InvariantCulture.LCID && lcid != s_english.LCID
            let locale = Locale(lcid)
            from stream in Optional(source.GetManifestResourceStream(name)).ToSeq()
            from row in SuperEnumerable.Using(() => stream, static owned => XDocument.Load(owned).Descendants("RMASTRING"))
            from english in Optional(row.Attribute("English")?.Value).ToSeq()
            from local in Optional(row.Attribute("Localized")?.Value).ToSeq()
            let parts = english.Split("[[", 2)
            orderby lcid, parts.Length
            select (Key: parts[0], Locale: locale, Text: local))
            .ToLookup(static row => row.Key, static row => (row.Locale, row.Text), StringComparer.Ordinal);
        Seq<(CultureInfo Language, XName Locale)> languages = Messages.Languages(source)
            .Map(static language => (Language: language, Locale: Locale(CultureInfo.CreateSpecificCulture(language.Name).LCID))).Filter(static row => row.Locale != s_source).Strict();
        return memo((string english) => (s_source, messages.Localized(s_english, english)).Cons(toSeq(
            languages.Choose(row => messages.Pattern(row.Language, english).Map(text => (row.Locale, Text: text)))
                .Concat(toSeq(resources[english])).DistinctBy(static row => row.Locale))).Strict());
    }

    internal XElement Text(string element, string english)
        => new(element, _localized(english).Map(static row => new XElement(row.Locale, row.Text)));

    private Seq<XElement> Tooltip(CommandPresentation presentation) {
        Seq<XElement> texts = (presentation.Help.ToSeq() + presentation.Notes).Bind(_localized).Map(static row => row.Locale).Distinct()
            .Choose(locale => presentation.Tooltip(english => {
                Seq<(XName Locale, string Text)> rows = _localized(english);
                return rows.Find(row => row.Locale == locale).IfNone(rows[0]).Text;
            })
                .Map(text => new XElement(locale, text))).Strict();
        return texts.IsEmpty ? [] : [new XElement("tooltip", texts), new XElement("help_text", texts)];
    }

    // --- [ICONS]

    internal Seq<XAttribute> Bitmap(Option<IconResource> icon) => icon.Map(held => new XAttribute("bitmap_id", IconId(held))).ToSeq();

    private Guid IconId(IconResource icon)
        => icon switch {
            IconResource.Embedded { Assembly: var assembly, Id: var id } => Uuid.NewNameBased(Id, $"icon/{assembly.GetName().Name}/{id}"),
            IconResource.Host { Id: var id } => Uuid.NewNameBased(Id, $"icon/{id:D}"),
            IconResource.Inline art => Uuid.NewNameBased(Id, $"icon/{art.Id:D}"),
        };

    private Fin<XElement> Icon(IconResource icon)
        => icon switch {
            IconResource.Embedded { Assembly: var assembly, Id: var id }
                => Svg(assembly, Seq(Variant(id, _target.ResourceSuffix), id)).ToFin(Fault.Of(RuiReason.Missing, id)).Map(light =>
                RuiElement.Node("icon", IconId(icon),
                    new XAttribute("name", id),
                    new XElement("light", light.Drawing),
                    Svg(assembly, Seq(light.Key, id).Bind(static key => Seq(Variant(key, "_darkmode"), Variant(key, ".dark"))))
                        .Map(static dark => new XElement("dark", dark.Drawing)).ToSeq())),
            IconResource.Host { Id: var id } => RuiElement.Node("icon", IconId(icon), new XAttribute("resource", id)),
            IconResource.Inline art => Try.lift(() => RuiElement.Node("icon", IconId(art), new XAttribute("name", art.Id),
                    new XElement("light", XElement.Parse(art.Svg)), art.Dark.Map(static svg => new XElement("dark", XElement.Parse(svg))).ToSeq())).Run()
                .MapFail(error => Fault.Of(RuiReason.Failed, art.Id, inner: error)),
        };

    private static string Variant(string id, string suffix) => Path.ChangeExtension(id, extension: null) + suffix + Path.GetExtension(id);

    private static Option<(string Key, XElement Drawing)> Svg(Assembly assembly, Seq<string> keys)
        => keys.Distinct().Choose(key => {
            using Stream? stream = assembly.GetManifestResourceStream(key);
            return Optional(stream).Map(held => (Key: key, Drawing: XElement.Load(held)));
        }).Head;

    // --- [MACROS]

    internal Fin<RuiScript> Script(Option<Macro> macro, CommandPresentation presentation)
        => macro.Traverse(static held => held.Text.Map(text => (Macro: held, Text: text))).As().Map(command => new RuiScript(
            Uuid.NewNameBased(Id, "macro_item/" + string.Concat(
                Seq(presentation.Name, command.Map(static held => held.Text), presentation.Caption, presentation.Tooltip(identity).Map(static help => "/" + help),
                    presentation.Icon.Map(icon => IconId(icon).ToString("D")), presentation.Platforms.Key)
                .Map(static part => part.Match(static field => string.Create(CultureInfo.InvariantCulture, $"{field.Length}:{field}"), static () => "0:")))),
            command, presentation));

    private XElement MacroItem(RuiScript script) {
        CommandPresentation presentation = script.Presentation;
        return RuiElement.Node("macro_item", script.Id,
            Bitmap(presentation.Icon),
            RuiElement.Platforms(presentation.Platforms),
            Text("text", presentation.Caption),
            Tooltip(presentation),
            Text("button_text", presentation.Caption),
            Text("menu_text", presentation.Caption),
            script.Command.Map(static command => new XElement("script", command.Text)).ToSeq());
    }

    private static Fin<Unit> Checked(Seq<CommandDefinition> registered, Seq<RuiScript> macros) {
        ILookup<string, CommandDefinition> commands = registered.ToLookup(static command => command.EnglishName, StringComparer.OrdinalIgnoreCase);
        return macros.Choose(static held => held.Command)
            .Bind(static command => command.Macro.Chain)
            .Distinct()
            .Filter(static macro => macro.Definition.IsSome)
            .Traverse(macro =>
                from command in toSeq(commands[macro.Command]).Head.ToFin(Fault.Of(RuiReason.Unregistered, macro.Command))
                from accepted in command.Accepts(macro.Steps).MapFail(error => Fault.Of(RuiReason.Refused, macro.Command, inner: error))
                select unit)
            .As()
            .Map(static _ => unit);
    }

    // --- [FILES]

    public static (string Code, string Message)[] WriteDiagnostics(string plugIn, string rui)
        => IO.lift(() => (FilePath.From(plugIn), FilePath.From(rui)).Apply(static (located, written) => (Located: located, Written: written)).As()
                .MapFail(error => Fault.Of(RuiReason.Arguments, (PlugIn: plugIn, Rui: rui), inner: error)))
            .Bind(static paths => Write(paths.Located, paths.Written))
            .RunSafe()
            .Match(Succ: static _ => [], Fail: RuiReason.Diagnostics);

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
        .MapFail(error => Fault.Wrap(error, RuiReason.Unloadable, Path.GetFileName(plugIn.To())));

    private static Fin<Option<PlugInDefinition>> Declared(Assembly plugIn) {
        string? name = plugIn.GetCustomAttributes<AssemblyMetadataAttribute>().FirstOrDefault(static entry => entry.Key is "RhinoPlugInDefinition")?.Value;
        Type[] candidates = name is { Length: > 0 } && plugIn.GetType(name) is { } declared ? [declared] : plugIn.GetTypes();
        return (from type in candidates
                where !type.IsInterface && !type.ContainsGenericParameters
                from contract in type.GetInterfaces()
                where contract.IsAssignableTo(typeof(IDefined<PlugInDefinition>))
                from getter in type.GetInterfaceMap(contract).TargetMethods
                select getter).DistinctBy(static getter => (getter.DeclaringType, getter.MetadataToken)).ToArray() switch {
                    [] => Option<PlugInDefinition>.None,
                    [var only] => Optional(only.Invoke(obj: null, parameters: null) as PlugInDefinition).ToFin(Fault.Of(RuiReason.Unloadable, only.DeclaringType)).Map(Some),
                    var getters => Fault.Of(RuiReason.Ambiguous, toSeq(getters).Map(static getter => getter.DeclaringType?.FullName)),
                };
    }

    // --- [DOCUMENTS]

    public static Fin<XDocument> Of(Assembly plugIn, RuiFile declared, Seq<CommandDefinition> registered)
        => Conversions.Identified(plugIn).MapFail(error => Fault.Of(RuiReason.Unidentified, plugIn.GetName().Name, inner: error))
            .Bind(file => new RuiDocument(file, plugIn).Compose(declared, registered));

    private Fin<XDocument> Compose(RuiFile declared, Seq<CommandDefinition> registered) {
        MenuElements menuElements = new(this);
        return from layout in (
                   Toolbars(declared),
                   Optional(declared.Extensions).Filter(static extensions => !extensions.IsEmpty).Traverse(menuElements.Extended).As(),
                   declared.Menus.Traverse(menuElements.Menu).As())
                   .Apply(static (bars, extensions, menus) => (bars.Groups, bars.Bars, Extended: extensions, Menus: menus.Somes())).As()
               let rows = (layout.Bars + layout.Extended.ToSeq() + layout.Menus).Strict()
               let scripts = rows.Bind(static row => row.Scripts).Strict()
               from accepted in Checked(registered, scripts)
               let art = toSeq((rows.Choose(static row => row.Art) + scripts.Choose(static script => script.Presentation.Icon)).DistinctBy(IconId))
               from elements in (
                   art.Traverse(Icon).As(),
                   Unique(layout.Bars.Map(static row => row.Element)),
                   Unique(layout.Groups),
                   Unique(scripts.Distinct().Map(MacroItem)),
                   Unique(layout.Menus.Map(static row => row.Element)))
                   .Apply(static (icons, bars, groups, macros, menus) => (Icons: icons, Bars: bars, Groups: groups, Macros: macros, Menus: menus)).As()
               select new XDocument(new XElement("RhinoUI",
                   new XAttribute("major_ver", 5), new XAttribute("minor_ver", 0), new XAttribute("guid", Id), new XAttribute("plug_in_guid", Id),
                   new XElement("extend_rhino_menus", layout.Extended.Map(static row => row.Element).ToSeq()),
                   new XElement("menus", elements.Menus),
                   new XElement("tool_bar_groups", elements.Groups),
                   new XElement("tool_bars", elements.Bars),
                   new XElement("macros", elements.Macros),
                   new XElement("icons", elements.Icons),
                   new XElement("bitmaps")));
    }

    private static Fin<Seq<XElement>> Unique(Seq<XElement> elements)
        => toSeq(elements.GroupBy(static element => element.Attribute("guid")?.Value, StringComparer.Ordinal)).Traverse(static group => {
            XElement first = group.First();
            return group.Skip(1).All(other => XNode.DeepEquals(first, other))
                ? (Fin<XElement>)first
                : Fault.Of(RuiReason.Repeated, first.Element("text")?.Elements().FirstOrDefault()?.Value ?? group.Key);
        }).As();

    private Fin<(Seq<XElement> Groups, Seq<RuiElement> Bars)> Toolbars(RuiFile declared) {
        Func<(ToolbarDefinition Toolbar, HostPlatforms Scope), ToolbarLayout> layoutOf = memo(((ToolbarDefinition Toolbar, HostPlatforms Scope) row) => {
            Guid bar = row.Toolbar.Id(Id);
            return new ToolbarLayout(row.Scope == row.Toolbar.Presentation.Platforms ? bar : Uuid.NewNameBased(bar, row.Scope.Key), row.Toolbar, row.Scope);
        });

        Seq<(ToolbarContainer Container, Seq<RuiTab> Tabs)> containers = toSeq(declared.Containers.Map(static owner => (Container: owner, Scope: owner.Presentation.Platforms))
            .Fold(ImmutableDictionary.Create<ToolbarContainer, Layout>(ReferenceEqualityComparer.Instance), Visit)
            .Where(static row => !row.Value.Tabs.IsEmpty).OrderBy(static row => row.Value.Index).Select(static row => (row.Key, row.Value.Tabs))).Strict();
        Seq<RuiTab> tabs = containers.Bind(static held => held.Tabs).Strict();
        return from identified in Fault.Unless(tabs.ForAll(static tab => tab.Id != Guid.Empty), RhinoReason.Invalid, nameof(ToolbarDefinition.Tab))
               let repeated = toSeq(tabs.CountBy(static tab => tab.Id)).Find(static row => row.Value > 1)
               from distinct in Fault.Unless(repeated.IsNone, RuiReason.Repeated, repeated.Map(static row => row.Key))
               let copies = toSeq(tabs.GroupBy(static tab => tab.Layout.Id).SelectMany(static same =>
                   same.Skip(1).Select(tab => (Tab: tab.Id, Copy: Uuid.NewNameBased(same.Key, tab.Id.ToString("D")), tab.Layout)))).Strict()
               let copied = toHashMap(copies.Map(static held => (held.Tab, held.Copy)))
               let roots = (declared.Toolbars.Map(toolbar => layoutOf((toolbar, toolbar.Presentation.Platforms))) + tabs.Map(static tab => tab.Layout)).Distinct()
               let bars = roots.Bind(static root => root.Reachable).Map(static bar => (bar.Id, Layout: bar)) + copies.Map(static held => (Id: held.Copy, held.Layout))
               from rendered in bars.Traverse(held => held.Layout.Write(this, held.Id)).As()
               select (containers.Map(held => ToolbarLayout.Container(this, held.Container, held.Tabs, copied)), rendered);

        ImmutableDictionary<ToolbarContainer, Layout> Visit(ImmutableDictionary<ToolbarContainer, Layout> graph, (ToolbarContainer Container, HostPlatforms Scope) next) {
            Layout? prior = graph.GetValueOrDefault(next.Container);
            return prior is not null && (prior.Scope == next.Scope || prior.Scope == HostPlatforms.All) ? graph : Expand(prior is null ? next.Scope : HostPlatforms.All);

            ImmutableDictionary<ToolbarContainer, Layout> Expand(HostPlatforms scope) {
                Seq<RuiTab> visible = Tabs(next.Container, scope);
                return visible.Choose(static tab => tab.Sidebar).Fold(graph.SetItem(next.Container, new Layout(prior?.Index ?? graph.Count, scope, visible)), Visit);
            }
        }

        Seq<RuiTab> Tabs(ToolbarContainer owner, HostPlatforms allowed) {
            Guid container = owner.Id(Id);
            return (
                from held in toSeq(owner.Tabs).Map(static (tab, index) => (Tab: tab, Index: index))
                from layout in Available(held.Tab, allowed).ToSeq()
                let sidebar = from row in held.Tab.Sidebar
                              from platform in row.Presentation.Platforms.Within(layout.Scope)
                              where toSeq(row.Tabs).Exists(tab => Available(tab, platform).IsSome)
                              select (Container: row, Scope: platform)
                select new RuiTab(held.Tab.TabId(container, held.Index), held.Tab, layout, sidebar)).Strict();
        }

        Option<ToolbarLayout> Available(ToolbarDefinition tab, HostPlatforms allowed)
            => tab.Presentation.Platforms.Within(allowed).Map(scope => layoutOf((tab with { Tab = None, AsMenu = false, Sidebar = None }, scope))).Filter(static layout => layout.Visible);
    }
}
