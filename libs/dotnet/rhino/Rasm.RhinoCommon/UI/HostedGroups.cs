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
            => new Grouped<TState>(groups.IsEmpty ? Group.Derived<TState>() : groups, clock, state, actions);
    }

    public static IO<Seq<Command<TState>>> Values<TState>(HistoryBinding history) where TState : notnull
        => IO.pure(Seq(
            Command<TState>(nameof(HistoryBinding.Undo), history.Undo.Map(unit), IconResource.Options),
            Command<TState>(nameof(HistoryBinding.Redo), history.Redo.Map(unit), IconResource.Options),
            Command<TState>(nameof(HistoryBinding.Clear), history.Clear, IconResource.Options)));

    public static IO<Seq<Command<TState>>> Presets<TState>(PresetBinding presets) where TState : notnull
        => presets.Shelf.Map(shelf =>
            Seq(Command<TState>("Back", presets.Stepped(-1).Map(unit), IconResource.Presets),
                Command<TState>("Next", presets.Stepped(1).Map(unit), IconResource.Presets))
            + shelf.Listed.Map(preset => Command<TState>((string)preset.Name, presets.Apply(preset).Map(unit), IconResource.Presets)));

    private static Command<TState> Command<TState>(string name, IO<Unit> run, IconResource icon) where TState : notnull
        => Row.Run<TState>(name, _ => run) with { Icon = icon.Drawn.ToOption() };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

file sealed record Grouped<TState>(Seq<Group<TState>> Groups, TimeProvider Clock, Func<RowScope, StateSource<TState>> State, Seq<IO<Seq<Command<TState>>>> Actions) : Child where TState : notnull {
    public override IO<Mounted> Mount(RowScope scope)
        => from control in use(() => new InterfaceControl(Clock))
           from source in scope.Mode.Over(State(scope))
           from refreshed in use(IO.lift(static () => Conduit.make(Buffer<Unit>.Newest(1))), static signal => signal.Complete())
           from edited in use(IO.lift(static () => Conduit.make(Buffer<Unit>.Newest(1))), static signal => signal.Complete())
           let tracked = source with { Changed = Source.merge(source.Changed, refreshed.Source), Write = commit => source.Write(commit) >> edited.Post(unit) }
           let reset = Reset
           from host in use(() => new ViewportPaneHost(control.Host, scope.Document, None))
           from appearance in host.Appearance
           from store in use(Store.Open(tracked, appearance.Format))
           from layout in IO.lift(() => scope.Settings.Map(node => Preference.Of(node, new Key.Named(nameof(SessionLayout)), new SessionLayout(new Key.Named(scope.Identity.Name))).State))
           from actions in Actions.MapM(identity)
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
               Reread = refreshed.Post(unit),
               Reset = reset.Traverse(tracked.Write).As().Map(static _ => unit),
               Edited = HostEvent.Of(edited.Source),
           };

    private Option<Commit<TState>> Reset {
        get {
            Seq<Func<TState, Fin<TState>>> steps = Fields(Groups.Map(static Row<TState> (group) => group)).Choose(static field => field.Read(Defaults.Instance)).Strict();
            return steps.IsEmpty ? None : Some(new Commit<TState>(nameof(Mounted.Reset), state => steps.FoldM(state, static (held, step) => step(held)).As()));
        }
    }

    private static Seq<Field<TState>> Fields(Seq<Row<TState>> rows)
        => rows.Bind(static row => row switch {
            Field<TState> field => field.Cons(Fields(field.Folded.Map(static Row<TState> (group) => group).ToSeq())),
            Group<TState> group => Fields(group.Rows + group.On.Map(static Row<TState> (field) => field).ToSeq()),
            Command<TState> or Display<TState> => [],
        });

    private sealed record Defaults : FieldReader<TState, Option<Func<TState, Fin<TState>>>> {
        internal static Defaults Instance { get; } = new();

        public override Option<Func<TState, Fin<TState>>> Read<T>(Field<TState, T> field) => Defaulted(field.Member);

        public override Option<Func<TState, Fin<TState>>> Read<T>(Items<TState, T> items) => Defaulted(items.Member);

        private static Option<Func<TState, Fin<TState>>> Defaulted<T>(Property<TState, T> member) where T : notnull
            => from rest in member.Default
               from write in member.Write
               select (Func<TState, Fin<TState>>)(state => write(state, rest(state)));
    }
}
