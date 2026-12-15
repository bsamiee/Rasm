using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Eto;
using Rasm.UI.Interfaces;
using Rasm.UI.Mounting;

namespace Rasm.RhinoCommon.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostedGroups {
    extension<TState>(Seq<Group<TState>> groups) where TState : notnull {
        public Child In(Func<RowScope, StateSource<TState>> state, params Seq<Command<TState>> actions)
            => new Child.Hosted(scope => Opened(groups, scope, scope.Mode.Over(state(scope)), actions));
    }

    public static Seq<Command<TState>> Values<TState>(HistoryBinding history) where TState : notnull
        => Seq((Name: nameof(HistoryBinding.Undo), Run: history.Undo.Map(static _ => unit)), (Name: nameof(HistoryBinding.Redo), Run: history.Redo.Map(static _ => unit)), (Name: nameof(HistoryBinding.Clear), Run: history.Clear))
            .Map(row => Effected<TState>(row.Name, row.Run, IconResource.Options));

    public static Seq<Command<TState>> Presets<TState>(PresetBinding presets) where TState : notnull
        => Seq((Name: "Back", Steps: -1), (Name: "Next", Steps: 1)).Map(row => Effected<TState>(row.Name, presets.Stepped(row.Steps).Map(static _ => unit), IconResource.Presets));

    private static Command<TState> Effected<TState>(string name, IO<Unit> run, IconResource icon) where TState : notnull
        => Row<TState>.Run(name, _ => FinSucc(run)) with { Icon = icon.Drawn.ToOption() };

    private static IO<Eto.Forms.Control> Opened<TState>(Seq<Group<TState>> groups, RowScope scope, StateSource<TState> source, Seq<Command<TState>> actions) where TState : notnull
        => from control in use(() => new InterfaceControl(TimeProvider.System))
           from store in use(Store<TState>.Open(source))
           from host in use(() => new ViewportPaneHost(control.Host, scope.Document, None))
           from layout in IO.lift(() => scope.Settings.Map(node => Preference.Of(node, new Key.Named(nameof(SessionLayout)), new SessionLayout(new Key.Named(scope.Identity.Name))).State))
           from session in use(InterfaceSession<TState>.Open(
               host,
               store,
               layout,
               new Interface<TState>(new Tool<TState>(scope.Identity.Name, groups) {
                   Actions = actions + Defaulted<TState>().Map(static change => (Command<TState>)Row<TState>.Change(nameof(Mounted.Reset), change)).ToSeq(),
               }),
               TimeProvider.System))
           select (Eto.Forms.Control)control;

    private static Option<Func<TState, Fin<TState>>> Defaulted<TState>() where TState : notnull
        => Fields(Group<TState>.Derived.Bind(static group => group.Rows)).Choose(static field => field.Read(new Defaults<TState>())) switch {
            { IsEmpty: true } => None,
            var steps => Some<Func<TState, Fin<TState>>>(state => steps.Fold(FinSucc(state), static (held, step) => held.Bind(step))),
        };

    private static Seq<Field<TState>> Fields<TState>(Seq<Row<TState>> rows) where TState : notnull
        => rows.Bind(static row => row switch {
            Field<TState> field => Seq(field),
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
