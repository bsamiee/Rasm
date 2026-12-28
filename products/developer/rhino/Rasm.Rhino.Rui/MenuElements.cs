using System.Xml.Linq;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Toolbars;
using SuperLinq;

namespace Rasm.Rhino.Rui;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class MenuElements(RuiDocument document) {
    internal Fin<RuiElement> Extended(Seq<MenuExtension> extensions)
        => from _ in extensions.Traverse(static extension => extension.Validate().Bind(_ => Unlinked(extension.Groups, extension.Text))).As()
           from sections in extensions.Traverse(extension => Rows(MenuEntry.Of(document.Id, extension), Some(extension.Text))).As()
           let rows = sections.Flatten()
           select new RuiElement(RuiElement.Node("menu", RuiFile.ExtensionsId(document.Id), rows.Map(static row => row.Element)),
               HostPlatforms.All, rows.Bind(static row => row.Scripts));

    internal Fin<Option<RuiElement>> Menu(CommandItem<Macro> menu)
        => Unlinked([[menu]], menu.Presentation.Name)
            .Bind(_ => Submenu(RuiFile.MenuId(document.Id, menu), menu.Presentation, MenuEntry.Of(document.Id, menu), None));

    private static Fin<Unit> Unlinked(Seq<Seq<CommandItem<Macro>>> groups, string subject)
        => Fault.Unless(!groups.Flatten().Exists(static root => SuperEnumerable.TraverseDepthFirst(root, static item => item.Groups.Flatten())
            .Any(static item => item.Link.IsSome)), RuiReason.Linked, subject);

    private Fin<Option<RuiElement>> Submenu(Guid id, CommandPresentation presentation, Seq<MenuEntry<Macro>> entries, Option<string> path)
        => Rows(entries, None).Map(rows => Optional(rows).Filter(static children => !children.IsEmpty).Map(children => {
            HostPlatforms scope = RuiElement.Coverage(children.Map(static row => row.Scope));
            return new RuiElement(RuiElement.Node("menu", id, Placed(path), RuiElement.Platforms(scope), document.Text("text", presentation.Caption), children.Map(static row => row.Element)),
                scope, children.Bind(static row => row.Scripts));
        }));

    private Fin<Seq<RuiElement>> Rows(Seq<MenuEntry<Macro>> entries, Option<string> path)
        => toSeq(entries.Segment(static row => row.Item.IsNone))
            .Traverse(section => toSeq(section).Choose(static entry => entry.Item.Map(item => (Entry: entry, Item: item))).Traverse(row => Line(row.Entry, row.Item, path)).As()
                .Map(rows => (Gap: section[0].Id, Rows: rows.Somes().Strict()))).As()
            .Map(groups => RuiElement.Separated(groups, (id, scope) =>
                RuiElement.Node("menu_item", id, Placed(path), RuiElement.Platforms(scope), new XAttribute("item_type", "separator"))));

    private Fin<Option<RuiElement>> Line(MenuEntry<Macro> entry, CommandItem<Macro> item, Option<string> path)
        => !entry.Children.IsEmpty
            ? Submenu(entry.Id, item.Presentation, entry.Children, path)
            : document.Script(item.Action, item.Presentation).Map(macro => Some(new RuiElement(
                RuiElement.Node("menu_item", entry.Id, Placed(path), RuiElement.Platforms(item.Presentation.Platforms),
                    item.Marked.Map(_ => new XAttribute("item_type", entry.Exclusive ? "radio" : "check")).ToSeq(),
                    item.Enabled.IsSome || item.Marked.IsSome ? new XAttribute("DemandLoadUpdatePlugIn", value: true) : null,
                    document.Text("text", item.Presentation.Caption), new XElement("macro_id", macro.Id)),
                item.Presentation.Platforms, [macro])));

    private static Seq<XAttribute> Placed(Option<string> path) => path.Map(static held => new XAttribute("ExtendRhinoMenu", held)).ToSeq();
}
