using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MenuExtension {
    private const string Delimiter = "::";

    private MenuExtension(Seq<string> path, Seq<Seq<CommandItem<Macro>>> groups) => (Path, Text, Groups) = (path, string.Join(Delimiter, path), groups);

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
    public static Seq<MenuEntry<Macro>> Of(Guid file, MenuExtension extension)
        => Walked(RuiFile.ExtensionsId(file), extension.Groups, None, extension.Text);

    public static Seq<MenuEntry<Macro>> Of(Guid file, CommandItem<Macro>.Menu menu)
        => Walked(RuiFile.MenuId(file, menu), Groups(menu), menu.Enabled, "menu_item");

    internal static Seq<Seq<CommandItem<TAction>>> Groups<TAction>(CommandItem<TAction>.Menu menu) where TAction : notnull {
        Seq<CommandItem<TAction>> leading = Leading(menu.Primary, menu.Alternate);
        return leading.IsEmpty ? menu.Groups : leading.Cons(menu.Groups);
    }

    internal static Seq<CommandItem<TAction>> Leading<TAction>(
        Option<CommandItem<TAction>.Run> primary, Option<CommandItem<TAction>.Run> alternate) where TAction : notnull
        => alternate.Match(
            Some: press => primary.Map<CommandItem<TAction>>(run => run with { Alternate = None }).ToSeq()
                .Add(primary.Map(run => run.NamedAlternate(press)).IfNone(press)),
            None: () => primary.Map<CommandItem<TAction>>(static run => run).ToSeq());

    internal static Seq<MenuEntry<TAction>> Walked<TAction>(
        Guid menu, Seq<Seq<CommandItem<TAction>>> groups, Option<Condition<Option<RhinoDoc>>> enabled, string scope) where TAction : notnull
        => groups
            .Map(group => group.Bind(item => item switch {
                CommandItem<TAction>.Run run => Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(id => Presses(menu, id, run.Within(enabled), MenuMark.Check)),
                CommandItem<TAction>.Choice choice => choice.Runs.Map<Func<Guid, Seq<MenuEntry<TAction>>>>(member =>
                    id => Presses(menu, id, member.Within(enabled), MenuMark.Radio)),
                CommandItem<TAction>.Menu sub => Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(id =>
                    Submenu(id, sub, enabled)),
                CommandItem<TAction>.Link => Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(),
            }))
            .Filter(static group => !group.IsEmpty)
            .Intersperse(Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(static id => [new MenuEntry<TAction>.Separator(id)]))
            .Flatten()
            .Map((entry, index) => entry(RuiFile.ItemId(menu, scope, index)))
            .Flatten();

    private static Seq<MenuEntry<TAction>> Submenu<TAction>(Guid id, CommandItem<TAction>.Menu menu, Option<Condition<Option<RhinoDoc>>> enabled) where TAction : notnull {
        var gate = Condition.Within(menu.Enabled, enabled);
        return [new MenuEntry<TAction>.Submenu(id, menu with { Enabled = gate }, Walked(id, Groups(menu), gate, "menu_item"))];
    }

    private static Seq<MenuEntry<TAction>> Presses<TAction>(Guid menu, Guid id, CommandItem<TAction>.Run run, MenuMark mark) where TAction : notnull
        => [
            new MenuEntry<TAction>.Item(menu, id, run, mark),
            .. run.Alternate.Bind(press => press.Presentation.Platforms.Within(run.Presentation.Platforms)
                .Map(platform => new MenuEntry<TAction>.Item(menu, RuiFile.ItemId(id, "alternate", 0), run.NamedAlternate(press.Within(platform)), MenuMark.Check)))
                .ToSeq(),
        ];
}
