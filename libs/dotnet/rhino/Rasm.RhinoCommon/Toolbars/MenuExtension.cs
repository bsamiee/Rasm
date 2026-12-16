using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rhino.UI;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MenuExtension {
    private const string Delimiter = "::";

    private MenuExtension(Seq<string> path, Seq<Seq<CommandItem<Macro>>> groups)
        => (Path, Text, Groups) = (path, string.Join(Delimiter, path), groups);

    public Seq<string> Path { get; }
    public Seq<Seq<CommandItem<Macro>>> Groups { get; }
    public HostPlatforms Platforms { get; init; } = HostPlatforms.All;

    public string Text { get; }

    public static Fin<MenuExtension> Of(Seq<string> path, Seq<Seq<CommandItem<Macro>>> groups)
        => Fault.Unless(path.Count > 1 && path.ForAll(static segment => !string.IsNullOrWhiteSpace(segment) && !segment.Contains(Delimiter, StringComparison.Ordinal)),
            RhinoReason.Invalid, path).Map(_ => new MenuExtension(path.Strict(), groups));
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class MenuMark {
    public static readonly MenuMark Check = new("check", static (ui, held) => ui.Checked = held);
    public static readonly MenuMark Radio = new("radio", static (ui, held) => ui.RadioChecked = held);

    internal Action<RuiUpdateUi, bool> Apply { get; }
}

public closed record MenuEntry<TAction>(Guid Id) where TAction : notnull {
    public sealed record Separator(Guid Id) : MenuEntry<TAction>(Id);

    public sealed record Item(Guid Menu, Guid Id, CommandItem<TAction>.Run Run, MenuMark Mark) : MenuEntry<TAction>(Id);

    public sealed record Submenu(Guid Id, CommandItem<TAction>.Menu Menu, Seq<MenuEntry<TAction>> Children) : MenuEntry<TAction>(Id);

    internal Seq<Item> Items
        => this switch {
            Item { Run.Presentation.Platforms.IsCurrent: true } item => [item],
            Submenu { Menu.Presentation.Platforms.IsCurrent: true, Children: var children } => children.Bind(static child => child.Items),
            Separator or Item or Submenu => [],
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MenuEntry {
    public static Seq<MenuEntry<Macro>> Of(Guid file, MenuExtension extension) => Walked(RuiFile.ExtensionsId(file), extension.Groups, static run => run, extension.Text);

    public static Seq<MenuEntry<Macro>> Of(Guid file, CommandItem<Macro>.Menu menu)
        => Walked(RuiFile.MenuId(file, menu), menu.Groups, run => run.Within(menu.Enabled), "menu_item");

    internal static Seq<MenuEntry<TAction>> Walked<TAction>(
        Guid menu, Seq<Seq<CommandItem<TAction>>> groups, Func<CommandItem<TAction>.Run, CommandItem<TAction>.Run> within, string scope) where TAction : notnull
        => groups
            .Map(group => group.Bind(item => item switch {
                CommandItem<TAction>.Run run => Seq<Func<Guid, MenuEntry<TAction>>>(id => new MenuEntry<TAction>.Item(menu, id, within(run), MenuMark.Check)),
                CommandItem<TAction>.Choice choice => choice.Runs.Map<Func<Guid, MenuEntry<TAction>>>(member =>
                    id => new MenuEntry<TAction>.Item(menu, id, within(member), MenuMark.Radio)),
                CommandItem<TAction>.Menu sub => Seq<Func<Guid, MenuEntry<TAction>>>(id =>
                    new MenuEntry<TAction>.Submenu(id, sub, Walked(id, sub.Groups, run => within(run.Within(sub.Enabled)), "menu_item"))),
                CommandItem<TAction>.Link => Seq<Func<Guid, MenuEntry<TAction>>>(),
            }))
            .Intersperse(Seq<Func<Guid, MenuEntry<TAction>>>(static id => new MenuEntry<TAction>.Separator(id)))
            .Flatten()
            .Map((entry, index) => entry(RuiFile.ItemId(menu, scope, index)));
}
