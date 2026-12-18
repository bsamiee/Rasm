using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MenuExtension {
    private const string Delimiter = "::";

    private MenuExtension(Seq<string> path, Seq<Seq<CommandItem<Macro>>> groups) => (Path, Groups) = (path, groups);

    public Seq<string> Path { get; }
    public Seq<Seq<CommandItem<Macro>>> Groups { get; }
    public HostPlatforms Platforms { get; init; } = HostPlatforms.All;

    public string Text => string.Join(Delimiter, Path);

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
        => Walked(RuiFile.ExtensionsId(file), extension.Groups, None, extension.Platforms, extension.Text);

    public static Seq<MenuEntry<Macro>> Of(Guid file, CommandItem<Macro>.Menu menu)
        => Walked(RuiFile.MenuId(file, menu), Groups(menu, menu.Presentation.Platforms), menu.Enabled, menu.Presentation.Platforms, "menu_item");

    private static Seq<Seq<CommandItem<TAction>>> Groups<TAction>(CommandItem<TAction>.Menu menu, HostPlatforms scope) where TAction : notnull {
        Seq<CommandItem<TAction>> leading = CommandItem<TAction>.Leading(menu.Primary, menu.Alternate, scope).Map<CommandItem<TAction>>(static run => run);
        return leading.IsEmpty ? menu.Groups : leading.Cons(menu.Groups);
    }

    internal static Seq<MenuEntry<TAction>> Projected<TAction>(
        Guid menu,
        Seq<Seq<CommandItem<TAction>>> groups,
        string scope,
        bool includeLinks = false,
        bool nestChoices = false) where TAction : notnull
        => Visible(Walked(menu, groups, None, HostPlatforms.All, scope, includeLinks, nestChoices));

    private static Seq<MenuEntry<TAction>> Walked<TAction>(
        Guid menu,
        Seq<Seq<CommandItem<TAction>>> groups,
        Option<Condition<Option<RhinoDoc>>> enabled,
        HostPlatforms platforms,
        string scope,
        bool includeLinks = false,
        bool nestChoices = false) where TAction : notnull
        => groups
            .Map(group => group.Bind(item => item switch {
                CommandItem<TAction>.Run run => run.Presentation.Platforms.Within(platforms).Match(
                    Some: scoped => Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(id => Presses(menu, id, run.Within(enabled).Within(scoped), MenuMark.Check)),
                    None: static () => Seq<Func<Guid, Seq<MenuEntry<TAction>>>>()),
                CommandItem<TAction>.Choice choice => choice.Presentation.Platforms.Within(platforms).Match(
                    Some: scoped => nestChoices
                        ? Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(id => {
                            Option<Condition<Option<RhinoDoc>>> gate = Condition.Within(choice.Enabled, enabled);
                            Seq<MenuEntry<TAction>> children = choice.Members
                                .Choose(member => member.Presentation.Platforms.Within(scoped).Map(narrow => member.Within(gate).Within(narrow)))
                                .Map((member, index) => Presses(id, RuiFile.ItemId(id, "menu_item", index), member, MenuMark.Radio))
                                .Flatten()
                                .Strict();
                            return children.IsEmpty
                                ? []
                                : [new MenuEntry<TAction>.Submenu(id, new CommandItem<TAction>.Menu(choice.Presentation with { Platforms = scoped }, []) { Enabled = gate }, children)];
                        })
                        : choice.Runs.Choose(member => member.Presentation.Platforms.Within(scoped).Map(narrow => member.Within(enabled).Within(narrow)))
                            .Map<Func<Guid, Seq<MenuEntry<TAction>>>>(member => id => Presses(menu, id, member, MenuMark.Radio)),
                    None: static () => Seq<Func<Guid, Seq<MenuEntry<TAction>>>>()),
                CommandItem<TAction>.Menu sub => sub.Presentation.Platforms.Within(platforms).Match(
                    Some: scoped => Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(id => {
                        Option<Condition<Option<RhinoDoc>>> gate = Condition.Within(sub.Enabled, enabled);
                        return [new MenuEntry<TAction>.Submenu(id, sub with { Presentation = sub.Presentation with { Platforms = scoped }, Enabled = gate },
                            Walked(id, Groups(sub, scoped), gate, scoped, "menu_item", includeLinks, nestChoices))];
                    }),
                    None: static () => Seq<Func<Guid, Seq<MenuEntry<TAction>>>>()),
                CommandItem<TAction>.Link link => includeLinks
                    ? link.Presentation.Platforms.Within(platforms).Match(
                        Some: scoped => CommandItem<TAction>.Leading(link.Primary, link.Alternate, scoped)
                            .Map<Func<Guid, Seq<MenuEntry<TAction>>>>(run => id => Presses(menu, id, run.Within(Condition.Within(link.Enabled, enabled)), MenuMark.Check)),
                        None: static () => Seq<Func<Guid, Seq<MenuEntry<TAction>>>>())
                    : Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(),
            }))
            .Filter(static group => !group.IsEmpty)
            .Intersperse(Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(static id => [new MenuEntry<TAction>.Separator(id)]))
            .Flatten()
            .Map((entry, index) => entry(RuiFile.ItemId(menu, scope, index)))
            .Flatten()
            .Strict();

    private static Seq<MenuEntry<TAction>> Visible<TAction>(Seq<MenuEntry<TAction>> entries) where TAction : notnull {
        Seq<MenuEntry<TAction>> filtered = entries.Choose(static entry => entry switch {
            MenuEntry<TAction>.Separator separator => Some<MenuEntry<TAction>>(separator),
            MenuEntry<TAction>.Item { Run.Presentation.Platforms.IsCurrent: true } item => Some<MenuEntry<TAction>>(item),
            MenuEntry<TAction>.Item => Option<MenuEntry<TAction>>.None,
            MenuEntry<TAction>.Submenu { Menu.Presentation.Platforms.IsCurrent: true } submenu
                => Visible(submenu.Children) switch {
                    { IsEmpty: false } children => Some<MenuEntry<TAction>>(submenu with { Children = children }),
                    _ => Option<MenuEntry<TAction>>.None,
                },
            MenuEntry<TAction>.Submenu => Option<MenuEntry<TAction>>.None,
        }).Strict();

        (Seq<MenuEntry<TAction>> Rows, Option<MenuEntry<TAction>.Separator> Pending) separated = filtered.Fold(
            (Rows: Seq<MenuEntry<TAction>>(), Pending: Option<MenuEntry<TAction>.Separator>.None),
            static (acc, entry) => entry switch {
                MenuEntry<TAction>.Separator separator => acc.Rows.IsEmpty ? acc : (acc.Rows, Some(separator)),
                MenuEntry<TAction>.Item or MenuEntry<TAction>.Submenu => (acc.Pending.Match(
                    Some: pending => acc.Rows.Add(pending).Add(entry),
                    None: () => acc.Rows.Add(entry)), None),
            });
        return separated.Rows.Strict();
    }

    private static Seq<MenuEntry<TAction>> Presses<TAction>(Guid menu, Guid id, CommandItem<TAction>.Run run, MenuMark mark) where TAction : notnull
        => [
            new MenuEntry<TAction>.Item(menu, id, run, mark),
            .. run.Alternate.Bind(press => press.Presentation.Platforms.Within(run.Presentation.Platforms)
                .Map(platform => new MenuEntry<TAction>.Item(menu, RuiFile.ItemId(id, "alternate", 0), run.NamedAlternate(press.Within(platform)), MenuMark.Check)))
                .ToSeq(),
        ];
}
