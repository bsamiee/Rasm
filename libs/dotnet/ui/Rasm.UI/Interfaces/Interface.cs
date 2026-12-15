using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Styling;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Interface<TState>(params Seq<Tool<TState>> Tools) where TState : notnull {

    // --- [DECLARATION]

    public Seq<Pane<TState>> Panes { get; init; }
    public Seq<Row<TState>> Commands { get; init; }
    public Place ToolsAt { get; init; } = new Place.Panel();
    public Place NoticesAt { get; init; } = new Place.Floating(new UnitPoint(Fraction.Half, Fraction.MinValue));
    public Switcher Switcher { get; init; } = new();
    public bool Collapses { get; init; } = true;
    public Option<Shortcut> Hide { get; init; }
    public Option<Shortcut> Search { get; init; }
    public Func<Theme, Theme> Theme { get; init; } = identity;
    public Messages Messages { get; init; } = Messages.Of(typeof(TState).Assembly);

    // --- [CHECKS]

    public Fin<Interface<TState>> Checked
        => (Scopes.Bind(static scope => Repeated(scope, static row => row.Keys))
            + Scopes.Bind(static scope => scope.Bind(static row => row switch {
                Group<TState> group => Repeated(group.Rows, static held => held switch {
                    Field<TState> field => Some(field.Property.Key),
                    Command<TState> or Display<TState> or Group<TState> => held.Name.Map(static Key (name) => new Key.Named(name)),
                }),
                Field<TState> or Command<TState> or Display<TState> => Seq<Fin<Unit>>(),
            }))
            + Scopes.Bind(static scope => scope.Choose(static row => row switch {
                Field<TState> field => field.Control
                    .Filter(form => !form.Takes(StateShape.Of(field.Property.GetType().GetGenericArguments()[^1])))
                    .Map(Fin<Unit> (_) => Fault.Of(UIReason.Unfit, Named(field))),
                Command<TState> or Display<TState> or Group<TState> => None,
            })))
            .Traverse(static fault => fault).As()
            .Map(_ => this);

    private Seq<Seq<Row<TState>>> Scopes
        => (Tools.Map(static tool => tool.Groups.Map(static Row<TState> (group) => group) + tool.Actions.Map(static Row<TState> (action) => action))
            + Panes.Map(static pane => pane.Groups.Map(static Row<TState> (group) => group) + pane.Open.Map(static Row<TState> (open) => open).ToSeq())
            + Seq(Commands))
            .Map(Within);

    private static Seq<Row<TState>> Within(Seq<Row<TState>> rows)
        => rows.Bind(static row => row switch {
            Group<TState> group => Seq<Row<TState>>(group)
                + group.On.Map(static Row<TState> (on) => on).ToSeq()
                + group.Actions.Map(static Row<TState> (action) => action)
                + Within(group.Rows),
            Field<TState> or Command<TState> or Display<TState> => Seq(row),
        });

    private static Seq<Fin<Unit>> Repeated<TKey>(Seq<Row<TState>> rows, Func<Row<TState>, Option<TKey>> key) where TKey : notnull
        => toSeq(rows.Choose(row => key(row).Map(held => (Key: held, Name: Named(row)))).GroupBy(static pair => pair.Key))
            .Filter(static same => same.Skip(1).Any())
            .Map(static Fin<Unit> (same) => Fault.Of(UIReason.Repeated, toSeq(same).Map(static pair => pair.Name).Strict()));

    private static string Named(Row<TState> row)
        => row switch {
            Field<TState> field => field.Name.IfNone(field.Property.Name),
            Command<TState> or Display<TState> or Group<TState> => row.Name.IfNone(""),
        };
}

public sealed record Switcher {
    public Arrangement Arrangement { get; init; } = new Arrangement.Icons();
    public Side Side { get; init; } = Side.Top;
}

public sealed record Tool<TState>(string Name, params Seq<Group<TState>> Groups) where TState : notnull {
    public Option<Hue> Hue { get; init; }
    public Option<Icon> Icon { get; init; }
    public Option<string> Help { get; init; }
    public Seq<Command<TState>> Actions { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;
}
