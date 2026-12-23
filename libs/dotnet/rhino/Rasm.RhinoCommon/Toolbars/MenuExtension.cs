using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rhino;
using Rhino.UI;
using SuperLinq;

namespace Rasm.RhinoCommon.Toolbars;

// --- [TYPES] ---------------------------------------------------------------------------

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
        Seq<CommandItem<TAction>> leading = menu.Leading(scope).Map<CommandItem<TAction>>(static run => run);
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
        bool nestChoices = false) where TAction : notnull {
        return groups.Map(group => group.Bind(Project))
            .Filter(static group => !group.IsEmpty)
            .Intersperse(Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(static id => [new MenuEntry<TAction>.Separator(id)]))
            .Flatten()
            .Map((entry, index) => entry(RuiFile.ItemId(menu, scope, index)))
            .Flatten()
            .Strict();

        Seq<Func<Guid, Seq<MenuEntry<TAction>>>> Project(CommandItem<TAction> item)
            => item.Presentation.Platforms.Within(platforms).ToSeq().Bind<Func<Guid, Seq<MenuEntry<TAction>>>>(visible => {
                Option<Condition<Option<RhinoDoc>>> gate = Condition.Within(item.Enabled, enabled);
                return item switch {
                    CommandItem<TAction>.Run run => [id => Presses(menu, id, run.Within(visible, enabled), MenuMark.Check)],
                    CommandItem<TAction>.Link link => includeLinks ? Buttons(link.Leading(visible, gate), MenuMark.Check) : [],
                    CommandItem<TAction>.Choice choice => Choices(choice, visible, gate),
                    CommandItem<TAction>.Menu sub => [id => [new MenuEntry<TAction>.Submenu(
                        id, sub with { Presentation = sub.Presentation with { Platforms = visible }, Enabled = gate },
                        Walked(id, Groups(sub, visible), gate, visible, "menu_item", includeLinks, nestChoices))]],
                };
            });

        Seq<Func<Guid, Seq<MenuEntry<TAction>>>> Buttons(Seq<CommandItem<TAction>.Run> runs, MenuMark mark)
            => runs.Map<Func<Guid, Seq<MenuEntry<TAction>>>>(run => id => Presses(menu, id, run, mark));

        Seq<Func<Guid, Seq<MenuEntry<TAction>>>> Choices(CommandItem<TAction>.Choice choice, HostPlatforms visible, Option<Condition<Option<RhinoDoc>>> gate) {
            Seq<CommandItem<TAction>.Run> members = choice.Members.Choose(member => member.Scoped(visible, gate)).Strict();
            return nestChoices
                ? [id => members.IsEmpty ? [] : [new MenuEntry<TAction>.Submenu(id,
                    new CommandItem<TAction>.Menu(choice.Presentation with { Platforms = visible }, []) { Enabled = gate },
                    members.Map((member, index) => Presses(id, RuiFile.ItemId(id, "menu_item", index), member, MenuMark.Radio)).Flatten().Strict())]]
                : Buttons(members, MenuMark.Radio);
        }
    }

    private static Seq<MenuEntry<TAction>> Visible<TAction>(Seq<MenuEntry<TAction>> entries) where TAction : notnull
        => toSeq(entries.Segment(static entry => entry is MenuEntry<TAction>.Separator))
            .Map(static run => (Gap: toSeq(run).Head.Filter(static head => head is MenuEntry<TAction>.Separator), Rows: toSeq(run).Choose(Shown<TAction>).Strict()))
            .Filter(static run => !run.Rows.IsEmpty)
            .Map(static (run, index) => index is 0 ? run.Rows : run.Gap.ToSeq() + run.Rows)
            .Flatten()
            .Strict();

    private static Option<MenuEntry<TAction>> Shown<TAction>(MenuEntry<TAction> entry) where TAction : notnull
        => entry switch {
            MenuEntry<TAction>.Item { Run.Presentation.Platforms.IsCurrent: true } item => Some<MenuEntry<TAction>>(item),
            MenuEntry<TAction>.Submenu { Menu.Presentation.Platforms.IsCurrent: true } submenu => Visible(submenu.Children) switch {
                { IsEmpty: false } children => Some<MenuEntry<TAction>>(submenu with { Children = children }),
                _ => None,
            },
            MenuEntry<TAction>.Separator or MenuEntry<TAction>.Item or MenuEntry<TAction>.Submenu => None,
        };

    private static Seq<MenuEntry<TAction>> Presses<TAction>(Guid menu, Guid id, CommandItem<TAction>.Run run, MenuMark mark) where TAction : notnull
        => [
            new MenuEntry<TAction>.Item(menu, id, run, mark),
            .. run.Alternate.Map(press => new MenuEntry<TAction>.Item(menu, RuiFile.ItemId(id, "alternate", 0), run.NamedAlternate(press), MenuMark.Check)).ToSeq(),
        ];
}
