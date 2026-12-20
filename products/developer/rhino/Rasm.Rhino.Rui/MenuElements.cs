using System.Xml.Linq;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Toolbars;
using SuperLinq;

namespace Rasm.Rhino.Rui;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed class MenuElements(RuiDocument document) {

    internal Fin<RuiElement> Extended(Seq<MenuExtension> extensions)
        => from _ in extensions.Traverse(static extension => Unlinked(extension.Groups, extension.Text)).As()
           from sections in extensions.Traverse(extension => Rows(MenuEntry.Of(document.Id, extension), Some(extension.Text))).As()
           let rows = sections.Flatten()
           select new RuiElement(RuiElement.Node("menu", RuiFile.ExtensionsId(document.Id), rows.Map(static row => row.Element)),
               HostPlatforms.All, rows.Bind(static row => row.Scripts));

    internal Fin<Option<RuiElement>> Menu(CommandItem<Macro>.Menu menu)
        => Unlinked(menu.Groups, menu.Presentation.Name)
            .Bind(_ => Submenu(RuiFile.MenuId(document.Id, menu), menu.Presentation, MenuEntry.Of(document.Id, menu), None));

    private static Fin<Unit> Unlinked(Seq<Seq<CommandItem<Macro>>> groups, string subject)
        => Fault.Unless(!groups.Flatten().Exists(static root => SuperEnumerable.TraverseDepthFirst(root,
                static item => item is CommandItem<Macro>.Menu menu ? menu.Groups.Flatten() : Seq<CommandItem<Macro>>())
            .Any(static item => item is CommandItem<Macro>.Link)), RuiReason.Linked, subject);

    private Fin<Option<RuiElement>> Submenu(Guid id, CommandPresentation presentation, Seq<MenuEntry<Macro>> entries, Option<string> path)
        => Rows(entries, None).Map(rows => Optional(rows).Filter(static children => !children.IsEmpty).Map(children => {
            HostPlatforms scope = RuiElement.Coverage(children.Map(static row => row.Scope));
            return new RuiElement(RuiElement.Node("menu", id, Placed(path), RuiElement.Platforms(scope), document.Text("text", presentation.Caption), children.Map(static row => row.Element)),
                scope, children.Bind(static row => row.Scripts));
        }));

    private Fin<Seq<RuiElement>> Rows(Seq<MenuEntry<Macro>> entries, Option<string> path)
        => toSeq(entries.Segment(static row => row is MenuEntry<Macro>.Separator))
            .Traverse(section => toSeq(section).Traverse(entry => Entry(entry, path)).As()
                .Map(rows => (Gap: section.First().Id, Rows: rows.Somes().Strict()))).As()
            .Map(groups => RuiElement.Separated(groups, (id, scope) =>
                RuiElement.Node("menu_item", id, Placed(path), RuiElement.Platforms(scope), new XAttribute("item_type", "separator"))));

    private Fin<Option<RuiElement>> Entry(MenuEntry<Macro> entry, Option<string> path)
        => entry switch {
            MenuEntry<Macro>.Separator => Option<RuiElement>.None,
            MenuEntry<Macro>.Submenu submenu => Submenu(submenu.Id, submenu.Menu.Presentation, submenu.Children, path),
            MenuEntry<Macro>.Item item => document.Script(Some(item.Run.Action), item.Run.Presentation).Map(macro => Some(new RuiElement(
                RuiElement.Node("menu_item", item.Id, Placed(path), RuiElement.Platforms(item.Run.Presentation.Platforms),
                    item.Run.Marked.Map(_ => new XAttribute("item_type", item.Mark.Key)).ToSeq(),
                    item.Run.Enabled.IsSome || item.Run.Marked.IsSome ? new XAttribute("DemandLoadUpdatePlugIn", value: true) : null,
                    document.Text("text", item.Run.Presentation.Caption), new XElement("macro_id", macro.Id)),
                item.Run.Presentation.Platforms, [macro]))),
        };

    private static Seq<XAttribute> Placed(Option<string> path) => path.Map(static held => new XAttribute("ExtendRhinoMenu", held)).ToSeq();
}
