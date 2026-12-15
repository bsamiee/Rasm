using System.Xml.Linq;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Toolbars;
using SuperLinq;

namespace Rasm.Rhino.Rui;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MenuElements {

    // --- [MENUS]

    public static Fin<XElement> Extended(RuiDocument document, Seq<MenuExtension> extensions)
        => extensions.Traverse(static extension => Unlinked(extension.Groups, extension.Text)).As().Map(_ => new XElement("menu",
            new XAttribute("guid", RuiFile.ExtensionsId(document.File)),
            extensions.Bind(extension => Rows(document, MenuEntry.Of(document.File, extension), Some(extension.Text), extension.Platforms))));

    public static Fin<XElement> Menu(RuiDocument document, CommandItem<Macro>.Menu menu)
        => Unlinked(menu.Groups, menu.Presentation.Name).Map(_ => Element(
            document, RuiFile.MenuId(document.File, menu), [], menu, menu.Presentation.Platforms, Rows(document, MenuEntry.Of(document.File, menu), None, menu.Presentation.Platforms)));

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

    private static Seq<XElement> Rows(RuiDocument document, Seq<MenuEntry> entries, Option<string> path, HostPlatforms scope)
        => toSeq(entries.Choose(entry => Entry(document, entry, path, scope))
            .Segment(static row => row.Separator).Where(static rows => rows.Any(static row => !row.Separator))
            .SelectMany(static (rows, index) => rows.SkipWhile(row => row.Separator && index is 0)).Select(static row => row.Element));

    private static Option<(bool Separator, XElement Element)> Entry(RuiDocument document, MenuEntry entry, Option<string> path, HostPlatforms scope)
        => entry switch {
            MenuEntry.Separator { Id: var id } => (true, new XElement("menu_item", new XAttribute("guid", id), Placed(path), ToolbarElements.Platforms(scope), new XAttribute("item_type", "separator"))),
            MenuEntry.Item item => item.Run.Presentation.Platforms.Within(scope).Map(platform => (false, new XElement("menu_item",
                new XAttribute("guid", item.Id),
                Placed(path),
                ToolbarElements.Platforms(platform),
                item.Run.Marked.Map(_ => new XAttribute("item_type", item.Mark.Key)).ToSeq(),
                (item.Run.Enabled.IsSome || item.Run.Marked.IsSome) ? Seq(new XAttribute("DemandLoadUpdatePlugIn", value: true)) : Seq<XAttribute>(),
                document.Text.Of("text", item.Run.Presentation.Caption),
                new XElement("macro_id", document.MacroId(Some(item.Run.Action), item.Run.Presentation))))),
            MenuEntry.Submenu submenu =>
                from platform in submenu.Menu.Presentation.Platforms.Within(scope)
                let children = Rows(document, submenu.Children, None, platform)
                where !children.IsEmpty
                select (false, Element(document, submenu.Id, Placed(path), submenu.Menu, platform, children)),
        };

    private static Seq<XAttribute> Placed(Option<string> path) => path.Map(static held => new XAttribute("ExtendRhinoMenu", held)).ToSeq();

    // --- [MACROS]

    public static XElement MacroItem(RuiDocument document, Option<Macro> macro, Presentation presentation)
        => new("macro_item",
            new XAttribute("guid", document.MacroId(macro, presentation)),
            ToolbarElements.Bitmap(document, presentation.Icon).ToSeq(),
            ToolbarElements.Platforms(presentation.Platforms),
            document.Text.Of("text", presentation.Caption),
            presentation.Help.Map(help => document.Text.Of("tooltip", help)).ToSeq(),
            document.Text.Of("button_text", presentation.Caption),
            document.Text.Of("menu_text", presentation.Caption),
            macro.Map(static held => new XElement("script", held.Text)).ToSeq());

    public static Fin<Unit> Checked(Seq<CommandDefinition> registered, Seq<(Option<Macro> Macro, Presentation Presentation)> macros)
        => macros.Choose(static held => held.Macro).Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static macro => macro.Then.ToSeq()))).Distinct()
            .Traverse(macro => macro.Definition.Traverse(definition => (
                    Fault.Unless(registered.Exists(held => string.Equals(held.EnglishName, definition.EnglishName, StringComparison.Ordinal)), RuiReason.Unregistered, definition.EnglishName),
                    macro.Steps
                        .Choose(static step => step switch {
                            MacroStep.Assign assign => Some(assign),
                            MacroStep.Literal or MacroStep.Pause or MacroStep.Enter => None,
                        })
                        .Traverse(step => definition.Accepts(step).MapFail(error => Fault.Of(RuiReason.Refused, (Command: definition.EnglishName, step.Option), inner: error)))
                        .As())
                .Apply(static (_, _) => unit).As()).As())
            .As()
            .Map(static _ => unit);
}
