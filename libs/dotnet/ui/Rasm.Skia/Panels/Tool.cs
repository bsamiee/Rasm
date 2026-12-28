using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Media;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Page<TState>(string Name, params Seq<Group<TState>> Groups) where TState : notnull {
    private readonly Option<Seq<Group<TState>>> _groups = Groups.IsEmpty ? None : Some(Groups);
    private readonly Option<Option<Icon>> _icon;
    public Seq<Group<TState>> Groups { get => _groups.IfNone(Group.Derived<TState>); init => _groups = Some(value); }

    public Key Key { get => field ?? new Key.Named(Name); init; }
    public Option<Icon> Icon { get => _icon.IfNone(() => Appearances.Embedded(typeof(TState).Assembly, Name)); init => _icon = Some(value); }
    public Option<string> Help { get; init; }
    public Option<Shortcut> Keys { get; init; }
    public Option<Key> Focus { get; init; }
    public Option<Func<Snapshot<TState>, SessionView, SolvedTheme, Seq<Group<TState>>>> Composed { get; init; }

    internal Group<TState> Entry(Seq<Row<TState>> rows, Func<TState, bool> shown)
        => new(rows) { Key = Key, Name = Name, Help = Help, Shown = shown, Appearance = new RowAppearance { Icon = Some(Icon), Keys = Keys } };

    private protected TPage Lifted<TOuter, TPage>(TPage page, StateScope<TOuter, TState> scope) where TOuter : notnull where TPage : Page<TOuter>
        => page with {
            Name = scope.Worded(Name),
            Groups = Groups.Map(group => group.Under(scope)),
            Key = scope.Qualify(Key),
            Icon = Icon,
            Help = Help.Map(scope.Worded),
            Keys = Keys,
            Focus = Focus.Map(scope.Qualify),
            Composed = Composed.Map<Func<Snapshot<TOuter>, SessionView, SolvedTheme, Seq<Group<TOuter>>>>(compose => (snapshot, session, theme) =>
                compose(scope.In(snapshot), session, theme).Map(group => group.Under(scope))),
        };
}

public sealed record Tool<TState>(string Name, params Seq<Group<TState>> Groups) : Page<TState>(Name, Groups) where TState : notnull {
    public Seq<Command<TState>> Actions { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;
    [Description("Heading for the state being edited, in place of the name of the tool")]
    public Option<Func<TState, Heading>> Heading { get; init; }
    public ToolSearch<TState> Search { get; init; } = new();
    [Description("Content in place of the form of the groups, which it receives with the search applied. It scrolls by itself")]
    public Option<Func<Form<TState>, View>> Drawn { get; init; }

    public Key SearchField => new Key.Named(nameof(Search)).Under(Key);

    public Tool<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope) where TOuter : notnull
        => Lifted(new Tool<TOuter>(Name) {
            Actions = Actions.Map(action => action.Under(scope)),
            Shown = outer => scope.Read(outer).Exists(Shown),
            Heading = Heading.Map<Func<TOuter, Heading>>(heading => outer => scope.Read(outer).Map(heading).IfNone(() => new Heading(Name))),
            Search = Search.Under(scope),
            Drawn = Drawn.Map<Func<Form<TOuter>, View>>(draw => form => draw(form is Form<TState> own ? own : new Form<TState>(scope.In(form.State), Groups) {
                Filter = form.Filter, Results = form.Results,
            })),
        }, scope);
}

[Description("Search field over the rows of a tool")]
public sealed record ToolSearch<TState> where TState : notnull {
    [Description("Words in the empty field")]
    public Option<string> Prompt { get; init; }
    [Description("Puts the cursor in the field")]
    public Option<Shortcut> Keys { get; init; }
    [Description("Whether the field is offered, given the words typed since it was opened")]
    public Func<TState, Option<string>, bool> Shown { get; init; } = static (_, _) => true;
    [Description("Runs on Enter with the field and its words, in place of the first result")]
    public Option<Func<TState, Bound<string>, string, IO<Unit>>> Submitted { get; init; }
    public Option<Func<TState, IO<Unit>>> Closed { get; init; }

    internal ToolSearch<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope) where TOuter : notnull
        => new() {
            Prompt = Prompt.Map(scope.Worded),
            Keys = Keys,
            Shown = (outer, words) => scope.Read(outer).Exists(state => Shown(state, words)),
            Submitted = Submitted.Map<Func<TOuter, Bound<string>, string, IO<Unit>>>(submit => (outer, field, words) => scope.Read(outer).Map(state => submit(state, field, words)).IfNone(unitIO)),
            Closed = Closed.Map<Func<TOuter, IO<Unit>>>(close => outer => scope.Read(outer).Map(close).IfNone(unitIO)),
        };
}
