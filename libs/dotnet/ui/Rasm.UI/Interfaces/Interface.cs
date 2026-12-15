using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Motion;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Interface<TState>(params Seq<Tool<TState>> Tools) where TState : notnull {

    // --- [DECLARATION]

    public Seq<Pane<TState>> Panes { get; init; }
    public Seq<Row<TState>> Commands { get; init; }
    public Place ToolsAt { get; init; } = new Place.Panel();
    public Place NoticesAt { get; init; } = new Place.Floating(UnitPoint.Top);
    public Switcher Switcher { get; init; } = new();
    public bool Collapses { get; init; } = true;
    public Option<Shortcut> Hide { get; init; }
    public Option<Shortcut> Search { get; init; }
    public Func<Theme, Theme> Theme { get; init; } = identity;
    public Messages Messages { get; init; } = Messages.Of(typeof(TState).Assembly);

    // --- [CHECKS]

    private static readonly Opened s_opened = new();

    public Fin<Interface<TState>> Checked
        => (Placed.Map(static rows => Within(rows).Choose(Chorded))
                .Add(Within(Commands).Choose(Chorded)
                    + Hide.Map(static keys => (keys.Spelled, nameof(Hide))).ToSeq()
                    + Search.Map(static keys => (keys.Spelled, nameof(Search))).ToSeq())
                .Bind(static scope => Repeated(scope))
            + Placed.Add(Commands)
                .Bind(static rows => Within(rows)
                    .Choose(static Option<Seq<Row<TState>>> (row) => row switch {
                        Group<TState> group => Members(group),
                        Field<TState> or Command<TState> or Display<TState> => None,
                    })
                    .Add(rows))
                .Bind(static siblings => Repeated(siblings
                    .Filter(static row => row switch {
                        Field<TState> => true,
                        Command<TState> or Display<TState> or Group<TState> => row.Name.IsSome,
                    })
                    .Map(static row => (row.Key, Named(row)))))
            + Placed.Add(Commands)
                .Bind(Within)
                .Choose(static row => row switch {
                    Field<TState> field => field.Control.Map(form => Fault.Unless(form.Takes(field.Read(s_opened).Shape), UIReason.Unfit, Named(field))),
                    Command<TState> or Display<TState> or Group<TState> => Option<Fin<Unit>>.None,
                }))
            .Traverse(static check => check).As()
            .Map(_ => this);

    private Seq<Seq<Row<TState>>> Placed
        => Tools.Map(static Seq<Row<TState>> (tool) => [.. tool.Groups, .. tool.Actions])
            + Panes.Map(static Seq<Row<TState>> (pane) => [.. pane.Groups, .. pane.Open.ToSeq()]);

    internal static Seq<Row<TState>> Within(Seq<Row<TState>> rows)
        => rows.Bind(static row => row switch {
            Group<TState> group => Seq<Row<TState>>(group) + Within(Members(group)),
            Field<TState> field => Seq<Row<TState>>(field) + Within(field.Read(s_opened).Inner),
            Command<TState> or Display<TState> => Seq(row),
        });

    private static Seq<Row<TState>> Members(Group<TState> group) => [.. group.Rows, .. group.On.ToSeq(), .. group.Actions];

    private static Option<(string Chord, string Name)> Chorded(Row<TState> row) => row.Keys.Map(keys => (keys.Spelled, Named(row)));

    private static Seq<Fin<Unit>> Repeated<TKey>(Seq<(TKey Key, string Name)> held) where TKey : notnull
        => toSeq(held.GroupBy(static pair => pair.Key))
            .Filter(static same => same.Skip(1).Any())
            .Map(static Fin<Unit> (same) => Fault.Of(UIReason.Repeated, (same.Key, toSeq(same).Map(static pair => pair.Name).Strict())));

    private static string Named(Row<TState> row)
        => row switch {
            Field<TState> field => field.Name.IfNone(field.Property.Name),
            Command<TState> or Display<TState> or Group<TState> => row.Name.IfNone(string.Empty),
        };

    private sealed record Opened : FieldReader<TState, (StateShape Shape, Seq<Row<TState>> Inner)> {
        public override (StateShape Shape, Seq<Row<TState>> Inner) Read<T>(Field<TState, T> field) => (StateShape.Of<T>(), Seq<Row<TState>>());

        public override (StateShape Shape, Seq<Row<TState>> Inner) Read<T>(Items<TState, T> items) => (StateShape.Of<Seq<T>>(), [.. items.Selected.ToSeq(), .. items.Added.ToSeq()]);
    }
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

public sealed record Pane<TState>(string Name, Place Place, params Seq<Group<TState>> Groups) where TState : notnull {
    public Option<Field<TState, bool>> Open { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;
    public Arrangement Arrangement { get; init; } = new Arrangement.Form();
    public Option<Tier> Tier { get; init; }
    public Option<Entrance> Entrance { get; init; }
    public Sizing Width { get; init; } = Sizing.Content;
    public bool Captured { get; init; }
}

public sealed record Question<TAnswer>(string Title, TAnswer Initial, params Seq<Group<TAnswer>> Groups) where TAnswer : notnull {
    public Option<string> Accept { get; init; }
    public Emphasis Emphasis { get; init; } = Emphasis.Primary;
}

public sealed record Toast(string Text) {
    public Option<Hue> Hue { get; init; }
    public Option<Progress> Progress { get; init; }
    public Option<(string Name, IO<Unit> Run)> Action { get; init; }

    internal NodaTime.Duration Lifetime(Waits waits) => NodaTime.Duration.Max(waits.Reading.Least, waits.Reading.Each * Text.Length);
}

public closed record Place {
    public sealed record Panel : Place;

    public sealed record Beside(Option<Key> Source = default) : Place;

    public sealed record Floating(UnitPoint At) : Place {
        public Region Region { get; init; } = Region.Stage;
        public bool Movable { get; init; }
    }

    public sealed record Pointer : Place;

    public sealed record Modal : Place;
}

[SmartEnum]
public sealed partial class Region {
    public static readonly Region Stage = new(), Active = new(), Each = new();
}
