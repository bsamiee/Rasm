using System.Xml.Linq;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Toolbars;
using SuperLinq;

namespace Rasm.Rhino.Rui;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MenuElements {

    // --- [MENUS]

    public static Fin<XElement> Extended(RuiDocument document, Seq<MenuExtension> extensions)
        => from _ in extensions.Traverse(static extension => Unlinked(extension.Groups, extension.Text)).As()
           from rows in extensions.Traverse(extension => Rows(document, MenuEntry.Of(document.Id, extension), Some(extension.Text), extension.Platforms)).As()
           select new XElement("menu", new XAttribute("guid", RuiFile.ExtensionsId(document.Id)), rows.Flatten());

    public static Fin<XElement> Menu(RuiDocument document, CommandItem<Macro>.Menu menu)
        => Unlinked(menu.Groups, menu.Presentation.Name)
            .Bind(_ => Rows(document, MenuEntry.Of(document.Id, menu), None, menu.Presentation.Platforms))
            .Map(rows => Element(document, RuiFile.MenuId(document.Id, menu), [], menu, menu.Presentation.Platforms, rows));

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

    private static XElement Element(RuiDocument document, Guid id, Seq<XAttribute> placed, CommandItem<Macro>.Menu menu, HostPlatforms scope, Seq<XElement> rows)
        => new("menu", new XAttribute("guid", id), placed, ToolbarElements.Platforms(scope), document.Text.Of("text", menu.Presentation.Caption), rows);

    private static Fin<Seq<XElement>> Rows(RuiDocument document, Seq<MenuEntry<Macro>> entries, Option<string> path, HostPlatforms scope)
        => entries.Traverse(entry => Entry(document, entry, path, scope)).As().Map(static found => toSeq(found.Somes()
            .Segment(static row => row.Separator).Where(static rows => rows.Any(static row => !row.Separator))
            .SelectMany(static (rows, index) => rows.SkipWhile(row => row.Separator && index is 0)).Select(static row => row.Element)));

    private static Fin<Option<(bool Separator, XElement Element)>> Entry(RuiDocument document, MenuEntry<Macro> entry, Option<string> path, HostPlatforms scope)
        => entry switch {
            MenuEntry<Macro>.Separator { Id: var id } => Some((true,
                new XElement("menu_item", new XAttribute("guid", id), Placed(path), ToolbarElements.Platforms(scope), new XAttribute("item_type", "separator")))),
            MenuEntry<Macro>.Item item => item.Run.Presentation.Platforms.Within(scope).Traverse(platform =>
                document.Script(Some(item.Run.Action), item.Run.Presentation).Map(macro => (false, new XElement("menu_item",
                    new XAttribute("guid", item.Id),
                    Placed(path),
                    ToolbarElements.Platforms(platform),
                    item.Run.Marked.Map(_ => new XAttribute("item_type", item.Mark.Key)).ToSeq(),
                    (item.Run.Enabled.IsSome || item.Run.Marked.IsSome) ? Seq(new XAttribute("DemandLoadUpdatePlugIn", value: true)) : Seq<XAttribute>(),
                    document.Text.Of("text", item.Run.Presentation.Caption),
                    new XElement("macro_id", macro.Id))))).As(),
            MenuEntry<Macro>.Submenu submenu => submenu.Menu.Presentation.Platforms.Within(scope)
                .Traverse(platform => Rows(document, submenu.Children, None, platform).Map(children => (Platform: platform, Children: children))).As()
                .Map(held => from row in held
                             where !row.Children.IsEmpty
                             select (false, Element(document, submenu.Id, Placed(path), submenu.Menu, row.Platform, row.Children))),
        };

    private static Seq<XAttribute> Placed(Option<string> path) => path.Map(static held => new XAttribute("ExtendRhinoMenu", held)).ToSeq();

    // --- [MACROS]

    public static Fin<XElement> MacroItem(RuiDocument document, Option<Macro> macro, Presentation presentation)
        => document.Script(macro, presentation).Map(script => new XElement("macro_item",
            new XAttribute("guid", script.Id),
            ToolbarElements.Bitmap(document, presentation.Icon).ToSeq(),
            ToolbarElements.Platforms(presentation.Platforms),
            document.Text.Of("text", presentation.Caption),
            presentation.Help.ToSeq().Bind(help => Seq(document.Text.Of("tooltip", help), document.Text.Of("help_text", help))),
            document.Text.Of("button_text", presentation.Caption),
            document.Text.Of("menu_text", presentation.Caption),
            script.Text.Map(static text => new XElement("script", text)).ToSeq()));

    public static Fin<Unit> Checked(Seq<CommandDefinition> registered, Seq<(Option<Macro> Macro, Presentation Presentation)> macros) {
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
