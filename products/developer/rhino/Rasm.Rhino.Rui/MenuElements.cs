using System.Collections.Generic;
using System.Xml.Linq;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Toolbars;
using SuperLinq;

namespace Rasm.Rhino.Rui;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MenuElements {

    // --- [MENUS]

    public static Fin<RuiElement> Extended(RuiDocument document, Seq<MenuExtension> extensions)
        => from _ in extensions.Traverse(static extension => Unlinked(extension.Groups, extension.Text)).As()
           from rows in extensions.Traverse(extension => Rows(document, MenuEntry.Of(document.Id, extension), Some(extension.Text), extension.Platforms)).As()
           select Parent(new XElement("menu", new XAttribute("guid", RuiFile.ExtensionsId(document.Id))), rows.Flatten().Map(static row => row.Element));

    public static Fin<Option<RuiElement>> Menu(RuiDocument document, CommandItem<Macro>.Menu menu)
        => Unlinked(menu.Groups, menu.Presentation.Name)
            .Bind(_ => Rows(document, MenuEntry.Of(document.Id, menu), None, menu.Presentation.Platforms))
            .Map(rows => Coverage(Hosts(menu.Presentation.Platforms).Filter(platform => On(rows, platform)))
                .Map(scope => Element(document, RuiFile.MenuId(document.Id, menu), [], menu, scope, rows.Map(static row => row.Element))));

    private static Fin<Unit> Unlinked(Seq<Seq<CommandItem<Macro>>> groups, string subject)
        => Fault.Unless(
            !groups.Flatten().Exists(static root => SuperEnumerable.TraverseDepthFirst(root, static item => item switch {
                CommandItem<Macro>.Menu { Groups: var inner } => inner.Flatten(),
                CommandItem<Macro>.Run or CommandItem<Macro>.Choice or CommandItem<Macro>.Link => Seq<CommandItem<Macro>>(),
            }).Any(static item => item switch {
                CommandItem<Macro>.Link => true,
                CommandItem<Macro>.Run or CommandItem<Macro>.Choice or CommandItem<Macro>.Menu => false,
            })),
            RuiReason.Linked,
            subject);

    private static RuiElement Element(RuiDocument document, Guid id, Seq<XAttribute> placed, CommandItem<Macro>.Menu menu, HostPlatforms scope, Seq<RuiElement> rows)
        => Parent(new XElement("menu", new XAttribute("guid", id), placed, ToolbarElements.Platforms(scope), document.Text.Of("text", menu.Presentation.Caption)), rows);

    private static RuiElement Parent(XElement parent, Seq<RuiElement> children) {
        parent.Add(children.Map(static row => row.Element));
        return new RuiElement(parent, children.Bind(static row => row.Scripts), []);
    }

    private sealed record MenuRow(HostPlatforms Scope, RuiElement Element);

    private static Fin<Seq<MenuRow>> Rows(RuiDocument document, Seq<MenuEntry<Macro>> entries, Option<string> path, HostPlatforms scope)
        => from groups in toSeq(entries.Segment(static row => row is MenuEntry<Macro>.Separator))
               .Traverse(group => toSeq(group)
                   .Traverse(entry => Entry(document, entry, path, scope)).As()
                   .Map(rows => (Gap: group.FirstOrDefault() is MenuEntry<Macro>.Separator separator ? Some(separator.Id) : None, Rows: rows.Somes().Strict())))
               .As()
           let visible = groups.Filter(static group => !group.Rows.IsEmpty).Strict()
           let gaps = toHashMap(toSeq(
               from platform in Hosts(scope).AsEnumerable()
               from gap in visible.Filter(group => On(group.Rows, platform)).Skip(1).Choose(static group => group.Gap)
               group platform by gap into placement
               select (placement.Key, Coverage(placement).IfNone(scope))))
           select visible.Bind(group => (from id in group.Gap
                                        from platform in gaps.Find(id)
                                        select Separator(id, path, platform)).ToSeq() + group.Rows);

    private static MenuRow Separator(Guid id, Option<string> path, HostPlatforms scope)
        => new(scope, new RuiElement(new XElement("menu_item", new XAttribute("guid", id), Placed(path), ToolbarElements.Platforms(scope),
            new XAttribute("item_type", "separator")), [], []));

    private static Fin<Option<MenuRow>> Entry(RuiDocument document, MenuEntry<Macro> entry, Option<string> path, HostPlatforms scope)
        => entry switch {
            MenuEntry<Macro>.Separator => Option<MenuRow>.None,
            MenuEntry<Macro>.Item item => item.Run.Presentation.Platforms.Within(scope).Traverse(platform =>
                document.Script(Some(item.Run.Action), item.Run.Presentation).Map(macro => new MenuRow(platform, new RuiElement(
                    new XElement("menu_item",
                        new XAttribute("guid", item.Id),
                        Placed(path),
                        ToolbarElements.Platforms(platform),
                        item.Run.Marked.Map(_ => new XAttribute("item_type", item.Mark.Key)).ToSeq(),
                        (item.Run.Enabled.IsSome || item.Run.Marked.IsSome) ? Seq(new XAttribute("DemandLoadUpdatePlugIn", value: true)) : Seq<XAttribute>(),
                        document.Text.Of("text", item.Run.Presentation.Caption),
                        new XElement("macro_id", macro.Id)), [macro], [])))).As(),
            MenuEntry<Macro>.Submenu submenu => submenu.Menu.Presentation.Platforms.Within(scope)
                .Traverse(platform => Rows(document, submenu.Children, None, platform).Map(children => (Platform: platform, Children: children))).As()
                .Map(held => from row in held
                             from visible in Coverage(Hosts(row.Platform).Filter(platform => On(row.Children, platform)))
                             select new MenuRow(visible, Element(document, submenu.Id, Placed(path), submenu.Menu, visible, row.Children.Map(static child => child.Element)))),
        };

    private static Seq<HostPlatforms> Hosts(HostPlatforms scope) => scope == HostPlatforms.All ? ToolbarElements.Hosts : Seq(scope);

    private static bool On(Seq<MenuRow> rows, HostPlatforms platform) => rows.Exists(row => row.Scope.Within(platform).IsSome);

    private static Option<HostPlatforms> Coverage(IEnumerable<HostPlatforms> visible)
        => toSeq(visible).Strict() switch {
            [] => None,
            [var only] => Some(only),
            _ => Some(HostPlatforms.All),
        };

    private static Seq<XAttribute> Placed(Option<string> path) => path.Map(static held => new XAttribute("ExtendRhinoMenu", held)).ToSeq();

    // --- [MACROS]

    public static XElement MacroItem(RuiDocument document, RuiScript script) {
        Presentation presentation = script.Presentation;
        return new XElement("macro_item",
            new XAttribute("guid", script.Id),
            ToolbarElements.Bitmap(document, presentation.Icon).ToSeq(),
            ToolbarElements.Platforms(presentation.Platforms),
            document.Text.Of("text", presentation.Caption),
            presentation.Help.ToSeq().Bind(help => Seq(document.Text.Of("tooltip", help), document.Text.Of("help_text", help))),
            document.Text.Of("button_text", presentation.Caption),
            document.Text.Of("menu_text", presentation.Caption),
            script.Text.Map(static text => new XElement("script", text)).ToSeq());
    }

    public static Fin<Unit> Checked(Seq<CommandDefinition> registered, Seq<RuiScript> macros) {
        ILookup<string, CommandDefinition> commands = registered.ToLookup(static command => command.EnglishName, StringComparer.Ordinal);
        return macros.Choose(static held => held.Macro)
            .Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static macro => macro.Then.ToSeq())))
            .Distinct()
            .Filter(static macro => macro.Definition.IsSome)
            .Traverse(macro =>
                from command in toSeq(commands[macro.Command]).Head.ToFin(Fault.Of(RuiReason.Unregistered, macro.Command))
                from accepted in macro.Steps
                    .Choose(static step => step switch {
                        MacroStep.Assign assign => Some(assign),
                        MacroStep.Literal or MacroStep.Pause or MacroStep.Enter => None,
                    })
                    .Traverse(step => command.Accepts(step).MapFail(error => Fault.Of(RuiReason.Refused, (macro.Command, step.Option), inner: error)))
                    .As()
                select unit)
            .As()
            .Map(static _ => unit);
    }
}
