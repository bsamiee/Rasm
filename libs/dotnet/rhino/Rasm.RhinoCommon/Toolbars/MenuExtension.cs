using System.ComponentModel;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using SuperLinq;

namespace Rasm.RhinoCommon.Toolbars;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Items added to one of Rhino's own menus, found by its titles from the menu bar down")]
public sealed record MenuExtension(Seq<string> Path, Seq<Seq<CommandItem<Macro>>> Groups) {
    private const string Delimiter = "::";

    public HostPlatforms Platforms { get; init; } = HostPlatforms.All;

    public string Text => string.Join(Delimiter, Path);

    public Fin<Unit> Validate()
        => Fault.Unless(Path.Count > 1 && Path.ForAll(static segment => !string.IsNullOrWhiteSpace(segment) && !segment.Contains(Delimiter, StringComparison.Ordinal)),
            RhinoReason.Invalid, Path);
}

[Description("Line of a menu under the id Rhino updates it by. No item is a separator, and children are a submenu")]
public sealed record MenuEntry<TAction>(Guid Menu, Guid Id, Option<CommandItem<TAction>> Item, Seq<MenuEntry<TAction>> Children = default) where TAction : notnull {
    public bool Exclusive { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MenuEntry {
    public static Seq<MenuEntry<Macro>> Of(Guid file, MenuExtension extension)
        => Walked(RuiFile.ExtensionsId(file), extension.Groups, extension.Platforms, None, extension.Text, nests: false);

    public static Seq<MenuEntry<Macro>> Of(Guid file, CommandItem<Macro> menu)
        => Walked(RuiFile.MenuId(file, menu), Opened(menu), menu.Presentation.Platforms, menu.Enabled, "menu_item", nests: false);

    internal static Seq<MenuEntry<TAction>> Projected<TAction>(Guid menu, Seq<Seq<CommandItem<TAction>>> groups) where TAction : notnull
        => Shown(Walked(menu, groups, HostPlatforms.All, None, "command", nests: true));

    private static Seq<Seq<CommandItem<TAction>>> Opened<TAction>(CommandItem<TAction> item) where TAction : notnull
        => item.Action.IsSome || item.Alternate.IsSome ? Seq(item with { Groups = [], Exclusive = false, Enabled = None }).Cons(item.Groups) : item.Groups;

    private static Seq<MenuEntry<TAction>> Walked<TAction>(Guid menu, Seq<Seq<CommandItem<TAction>>> groups, HostPlatforms platforms,
        Option<Condition<Option<RhinoDoc>>> enabled, string scope, bool nests, bool exclusive = false) where TAction : notnull {
        return groups.Map(group => group.Choose(item => Narrowed(item, platforms, enabled)).Bind(item => Placed(item, exclusive)))
            .Filter(static group => !group.IsEmpty)
            .Intersperse(Seq<Func<Guid, Seq<MenuEntry<TAction>>>>(id => [new MenuEntry<TAction>(menu, id, None)]))
            .Flatten()
            .Map((entry, index) => entry(RuiFile.ItemId(menu, scope, index)))
            .Flatten()
            .Strict();

        Seq<Func<Guid, Seq<MenuEntry<TAction>>>> Placed(CommandItem<TAction> item, bool radio)
            => item switch {
                { Groups.IsEmpty: true } => [id => Clicks(menu, id, item, radio)],
                { Exclusive: true } when !nests => Opened(item).Flatten().Choose(member => Narrowed(member, item.Presentation.Platforms, item.Enabled)).Bind(member => Placed(member, radio: true)),
                _ => [id => Walked(id, Opened(item), item.Presentation.Platforms, item.Enabled, "menu_item", nests, item.Exclusive) switch {
                    { IsEmpty: true } => [],
                    var children => [new MenuEntry<TAction>(menu, id, item, children)],
                }],
            };
    }

    private static Option<CommandItem<TAction>> Narrowed<TAction>(CommandItem<TAction> item, HostPlatforms platforms, Option<Condition<Option<RhinoDoc>>> enabled) where TAction : notnull
        => item.Presentation.Platforms.Within(platforms).Map(within => item with {
            Presentation = item.Presentation with { Platforms = within },
            Enabled = Condition.Within(item.Enabled, enabled),
            Alternate = item.Alternate.Bind(press => Narrowed(press, within, enabled)),
        });

    private static Seq<MenuEntry<TAction>> Clicks<TAction>(Guid menu, Guid id, CommandItem<TAction> item, bool radio) where TAction : notnull
        => [
            .. Conversions.Present(item.Action.IsSome, new MenuEntry<TAction>(menu, id, item) { Exclusive = radio }).ToSeq(),
            .. item.Alternate.Filter(static press => press.Action.IsSome).Map(press => new MenuEntry<TAction>(menu, RuiFile.ItemId(id, "alternate", 0),
                string.Equals(press.Presentation.Caption, item.Presentation.Caption, StringComparison.Ordinal)
                    ? press with { Presentation = press.Presentation with { Caption = press.Presentation.Help.IfNone(press.Presentation.Caption) } } : press)).ToSeq(),
        ];

    private static Seq<MenuEntry<TAction>> Shown<TAction>(Seq<MenuEntry<TAction>> entries) where TAction : notnull
        => toSeq(entries.Segment(static entry => entry.Item.IsNone))
            .Map(static run => (Gap: toSeq(run).Filter(static entry => entry.Item.IsNone), Rows: toSeq(run).Choose(Shown).Strict()))
            .Filter(static run => !run.Rows.IsEmpty)
            .Map(static (run, index) => index is 0 ? run.Rows : run.Gap + run.Rows)
            .Flatten()
            .Strict();

    private static Option<MenuEntry<TAction>> Shown<TAction>(MenuEntry<TAction> entry) where TAction : notnull
        => entry.Item.Filter(static item => item.Presentation.Platforms.IsCurrent).Bind(_ => (entry.Children.IsEmpty, Shown(entry.Children)) switch {
            (true, _) => Some(entry),
            (false, { IsEmpty: false } children) => Some(entry with { Children = children }),
            (false, _) => None,
        });
}
