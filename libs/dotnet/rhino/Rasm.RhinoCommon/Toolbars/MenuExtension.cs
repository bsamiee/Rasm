using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rhino.UI;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MenuExtension {
    private MenuExtension(Seq<string> path, Seq<Seq<CommandItem<Macro>>> groups) => (Path, Groups) = (path, groups);

    public Seq<string> Path { get; }
    public Seq<Seq<CommandItem<Macro>>> Groups { get; }
    public HostPlatforms Platforms { get; init; } = HostPlatforms.All;

    public string Text => string.Join("::", Path);

    public static Fin<MenuExtension> Of(Seq<string> path, Seq<Seq<CommandItem<Macro>>> groups)
        => Fault.Unless(path.Count > 1, RhinoReason.Invalid, path).Map(_ => new MenuExtension(path, groups));
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class MenuMark {
    public static readonly MenuMark Check = new("check", static (ui, held) => ui.Checked = held);
    public static readonly MenuMark Radio = new("radio", static (ui, held) => ui.RadioChecked = held);

    public Action<RuiUpdateUi, bool> Apply { get; }
}

public closed record MenuEntry(Guid Id) {
    public sealed record Separator(Guid Id) : MenuEntry(Id);

    public sealed record Item(Guid Menu, Guid Id, CommandItem<Macro>.Run Run, MenuMark Mark) : MenuEntry(Id);

    public sealed record Submenu(Guid Id, CommandItem<Macro>.Menu Menu, Seq<MenuEntry> Children) : MenuEntry(Id);

    internal Seq<Item> Items
        => this switch {
            Item { Run.Presentation.Platforms.IsCurrent: true } item => [item],
            Submenu { Menu.Presentation.Platforms.IsCurrent: true, Children: var children } => children.Bind(static child => child.Items),
            Separator or Item or Submenu => [],
        };

    public static Seq<MenuEntry> Of(Guid file, MenuExtension extension) => Walked(RuiFile.ExtensionsId(file), extension.Groups, static run => run, extension.Text);

    public static Seq<MenuEntry> Of(Guid file, CommandItem<Macro>.Menu menu) => Walked(RuiFile.MenuId(file, menu), menu.Groups, run => run.Within(menu.Enabled), "menu_item");

    private static Seq<MenuEntry> Walked(Guid menu, Seq<Seq<CommandItem<Macro>>> groups, Func<CommandItem<Macro>.Run, CommandItem<Macro>.Run> within, string scope)
        => groups
            .Map(group => group.Bind(item => item switch {
                CommandItem<Macro>.Run run => Seq<Func<Guid, MenuEntry>>(id => new Item(menu, id, within(run), MenuMark.Check)),
                CommandItem<Macro>.Choice choice => choice.Members.Choose(member => member.Presentation.Platforms.Within(choice.Presentation.Platforms).Map<Func<Guid, MenuEntry>>(platforms =>
                    id => new Item(menu, id, within(member.Within(choice.Enabled)) with { Presentation = member.Presentation with { Platforms = platforms } }, MenuMark.Radio))),
                CommandItem<Macro>.Menu sub => Seq<Func<Guid, MenuEntry>>(id => new Submenu(id, sub, Walked(id, sub.Groups, run => within(run.Within(sub.Enabled)), "menu_item"))),
                CommandItem<Macro>.Link => Seq<Func<Guid, MenuEntry>>(),
            }))
            .Intersperse(Seq<Func<Guid, MenuEntry>>(static id => new Separator(id)))
            .Flatten()
            .Map((entry, index) => entry(RuiFile.ItemId(menu, scope, index)));
}
