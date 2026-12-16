using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Eto;
using Rasm.UI.Interfaces;
using Rasm.UI.Mounting;

namespace Rasm.RhinoCommon.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostedGroups {
    extension<TState>(Seq<Group<TState>> groups) where TState : notnull {
        public Child In(TimeProvider clock, Func<RowScope, StateSource<TState>> state, params Seq<IO<Seq<Command<TState>>>> actions)
            => new Grouped<TState>(groups, clock, state, actions);
    }

    public static IO<Seq<Command<TState>>> Values<TState>(HistoryBinding history) where TState : notnull
        => IO.pure(Seq(
            Effected<TState>(nameof(HistoryBinding.Undo), history.Undo.Map(static _ => unit), IconResource.Options),
            Effected<TState>(nameof(HistoryBinding.Redo), history.Redo.Map(static _ => unit), IconResource.Options),
            Effected<TState>(nameof(HistoryBinding.Clear), history.Clear, IconResource.Options)));

    public static IO<Seq<Command<TState>>> Presets<TState>(PresetBinding presets) where TState : notnull
        => presets.Shelf.Map(shelf => Seq(
                Effected<TState>("Back", presets.Stepped(-1).Map(static _ => unit), IconResource.Presets),
                Effected<TState>("Next", presets.Stepped(1).Map(static _ => unit), IconResource.Presets))
            + shelf.Listed.Map(preset => Effected<TState>((string)preset.Name, presets.Apply(preset).Map(static _ => unit), IconResource.Presets)));

    private static Command<TState> Effected<TState>(string name, IO<Unit> run, IconResource icon) where TState : notnull
        => Row.Run<TState>(name, _ => run) with { Icon = icon.Drawn.ToOption() };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

file sealed record Grouped<TState>(Seq<Group<TState>> Groups, TimeProvider Clock, Func<RowScope, StateSource<TState>> State, Seq<IO<Seq<Command<TState>>>> Actions) : Child where TState : notnull {
    public override IO<Mounted> Mount(RowScope scope)
        => from control in use(() => new InterfaceControl(Clock))
           from source in scope.Mode.Over(State(scope))
           let reset = Defaulted.Map(change => new Commit<TState>(nameof(Mounted.Reset), change))
           from host in use(() => new ViewportPaneHost(control.Host, scope.Document, None))
           from appearance in host.Appearance
           from store in use(Store.Open(source, appearance.Format))
           from layout in IO.lift(() => scope.Settings.Map(node => Preference.Of(node, new Key.Named(nameof(SessionLayout)), new SessionLayout(new Key.Named(scope.Identity.Name))).State))
           from actions in Actions.MapM(static actions => actions)
           from session in use(InterfaceSession.Open(
               host,
               store,
               layout,
               new Interface<TState>(new Tool<TState>(scope.Identity.Name, Groups) {
                   Actions = actions.Flatten() + reset.Map(static commit => (Command<TState>)Row.Change(commit.Name, commit.Change)).ToSeq(),
               }),
               Clock))
           select new Mounted(control) {
               Fills = true,
               Reset = reset.Traverse(source.Write).As().Map(static _ => unit),
               Edited = HostEvent.Of(store.Changed).Signal,
           };

    private Option<Func<TState, Fin<TState>>> Defaulted
        => Some(Fields(Groups.Bind(static group => group.Rows)).Choose(static row => row.Read(new Defaults<TState>())))
            .Filter(static steps => !steps.IsEmpty)
            .Map(static steps => (Func<TState, Fin<TState>>)(state => steps.FoldM(state, static (held, step) => step(held)).As()));

    private static Seq<Field<TState>> Fields(Seq<Row<TState>> rows)
        => rows.Bind(static row => row switch {
            Field<TState> field => field.Cons(Fields(field.Folded.ToSeq().Bind(static group => group.Rows))),
            Group<TState> group => Fields(group.Rows),
            Command<TState> or Display<TState> => [],
        });
}

file sealed record Defaults<TState> : FieldReader<TState, Option<Func<TState, Fin<TState>>>> where TState : notnull {
    public override Option<Func<TState, Fin<TState>>> Read<T>(Field<TState, T> field) => Defaulted(field.Member);

    public override Option<Func<TState, Fin<TState>>> Read<T>(Items<TState, T> items) => Defaulted(items.Member);

    private static Option<Func<TState, Fin<TState>>> Defaulted<T>(Property<TState, T> member) where T : notnull
        => from rest in member.Default
           from write in member.Write
           select (Func<TState, Fin<TState>>)(state => write(state, rest(state)));
}
