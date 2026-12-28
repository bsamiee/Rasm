using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Eto;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Mounting;
using Rasm.Skia.Panels;
using Rasm.Traversals;
using static Rasm.Editing.Store;

namespace Rasm.RhinoCommon.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostedGroups {
    private static readonly IconResource s_presets = new IconResource.Embedded(typeof(HostedGroups).Assembly, "presets.svg");
    private static readonly IconResource s_options = new IconResource.Embedded(typeof(HostedGroups).Assembly, "options.svg");

    extension<TState>(Seq<Group<TState>> groups) where TState : notnull {
        public Func<RowScope, IO<Mounted>> In(TimeProvider clock, Func<RowScope, StateSource<TState>> state, params Seq<IO<Seq<Command<TState>>>> actions)
            => scope => Mount(scope, groups.IsEmpty ? Group.Derived<TState>() : groups, clock, state(scope), actions);
    }

    public static HostView.Page Page<TState>(Preference<TState> settings, CommandPresentation presentation, TimeProvider clock, params Seq<Group<TState>> groups)
        where TState : notnull
        => new() { Identity = typeof(TState), Presentation = presentation, Kind = PageDialog.Options, Children = [groups.In(clock, _ => settings.State)] };

    public static IO<Seq<Command<TState>>> History<TState>(HistoryBinding history) where TState : notnull
        => IO.pure(Seq(
            Command<TState>(nameof(HistoryBinding.Undo), history.Undo.Map(unit), s_options),
            Command<TState>(nameof(HistoryBinding.Redo), history.Redo.Map(unit), s_options),
            Command<TState>(nameof(HistoryBinding.Clear), history.Clear, s_options)));

    public static IO<Seq<Command<TState>>> Presets<TState, T>(StateReading<Seq<Preset<T>>> presets, IO<Func<T, bool>> shown, Func<T, IO<Unit>> apply)
        where TState : notnull where T : notnull {
        return presets.Read.Map(listed =>
            Seq(Command<TState>("Back", Stepped(-1), s_presets), Command<TState>("Next", Stepped(1), s_presets))
            + listed.Map(preset => Command<TState>((string)preset.Name, Applied(preset), s_presets)));

        IO<Unit> Stepped(int steps)
            => from listed in presets.Read
               from matches in shown
               let current = listed.Find(preset => preset.Value.Exists(matches)).Map(static preset => preset.Id)
               from applied in Preset.Stepped(listed, current, steps).Traverse(Applied).As()
               select unit;

        IO<Unit> Applied(Preset<T> preset) => IO.lift(preset.Value).Bind(apply);
    }

    private static Command<TState> Command<TState>(string name, IO<Unit> run, IconResource icon) where TState : notnull => Row.Run<TState>(name, _ => run)
        .Styled(icon: icon.Drawn.ToOption());

    private static IO<Mounted> Mount<TState>(RowScope scope, Seq<Group<TState>> groups, TimeProvider clock, StateSource<TState> state, Seq<IO<Seq<Command<TState>>>> commands)
        where TState : notnull
        => from control in use(() => new InterfaceControl(clock))
           from source in scope.Mode.Over(state)
           from refreshed in use(IO.lift(static () => Conduit.make(Buffer<Unit>.Newest(1))), static signal => signal.Complete())
           from edited in use(IO.lift(static () => Conduit.make(Buffer<Unit>.Newest(1))), static signal => signal.Complete())
           let tracked = source with {
               Changed = Source.merge(source.Changed, refreshed.Source),
               Write = commit => source.Write(commit) >> edited.Post(unit),
           }
           let reset = Reset(groups)
           from host in use(() => new ViewportPaneHost(control.Host, scope.Document, None))
           from appearance in host.Appearance
           from store in Scoped(tracked, appearance.Format)
           from layout in IO.lift(() => scope.Settings.Map(node => Preference.Of(node,
               new Key.Named(nameof(SessionLayout)), new SessionLayout(new Key.Named(scope.Identity.Name))).State))
           from actions in commands.MapM(identity)
           from session in use(new Interface<TState>(new Tool<TState>(scope.Identity.Name, groups) {
               Actions = actions.Flatten() + reset.Map(static commit => (Command<TState>)Row.Change<TState>(commit.Name, commit.Change)).ToSeq(),
           }).Open(host, store, layout, clock))
           select new Mounted(control) {
               Fills = true,
               Reread = refreshed.Post(unit),
               Reset = reset.Traverse(tracked.Write).As().Map(static _ => unit),
               Edited = HostEvent.Of(edited.Source),
           };

    private static Option<Commit<TState>> Reset<TState>(Seq<Group<TState>> groups) where TState : notnull
        => Some(Fields(groups.Map(static Row<TState> (group) => group)).Choose(static member => member.Read(Defaults<TState>.Instance)).Strict())
            .Filter(static steps => !steps.IsEmpty)
            .Map(static steps => new Commit<TState>(nameof(Mounted.Reset), state => steps.FoldM(state, static (held, step) => step(held)).As()));

    private static Seq<Field<TState>> Fields<TState>(Seq<Row<TState>> rows) where TState : notnull
        => rows.Bind(static row => row switch {
            Field<TState> field => field.Cons(Fields(field.Folded.Map(static Row<TState> (group) => group).ToSeq())),
            Group<TState> group => Fields(group.Rows + group.On.Map(static Row<TState> (field) => field).ToSeq()),
            Command<TState> or Display<TState> => [],
        });

    private sealed record Defaults<TState> : FieldReader<TState, Option<Func<TState, Fin<TState>>>> where TState : notnull {
        internal static Defaults<TState> Instance { get; } = new();

        public override Option<Func<TState, Fin<TState>>> Read<T>(Field<TState, T> field) => Defaulted(field.Member);

        public override Option<Func<TState, Fin<TState>>> Read<T>(Items<TState, T> items) => Defaulted(items.Member);

        private static Option<Func<TState, Fin<TState>>> Defaulted<T>(Property<TState, T> member) where T : notnull
            => member.Default.Filter(_ => member.Write.IsSome).Map<Func<TState, Fin<TState>>>(read => state =>
                read(state).Match(Some: rest => member.Written(state, rest), None: () => state));
    }
}
