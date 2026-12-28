using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.HostViews;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Eto;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Panels;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostedGroups {
    private static readonly IconResource s_presets = new IconResource.Embedded(typeof(HostedGroups).Assembly, "presets.svg");
    private static readonly IconResource s_options = new IconResource.Embedded(typeof(HostedGroups).Assembly, "options.svg");

    extension<TState>(Seq<Group<TState>> groups) where TState : notnull {
        [Description("Mounts the groups over a state, with actions above them. An action gets the effect that shows it anew")]
        public Func<RowScope, IO<Mounted>> In(TimeProvider clock, Func<RowScope, StateSource<TState>> state, params Seq<Func<IO<Unit>, IO<Seq<Command<TState>>>>> actions)
            => scope => Mount(scope, groups, clock, state(scope), actions);

        public Func<RowScope, StateSource<TState>, IO<Mounted>> Form(TimeProvider clock)
            => (scope, state) => Mount(scope, groups, clock, state, []);
    }

    public static HostView.Page Page<TState>(Preference<TState> settings, CommandPresentation presentation, TimeProvider clock, params Seq<Group<TState>> groups)
        where TState : notnull
        => new() { Identity = typeof(TState), Presentation = presentation, Children = [groups.In(clock, _ => settings.State)] };

    public static Func<IO<Unit>, IO<Seq<Command<TState>>>> History<TState>(HistoryBinding history) where TState : notnull
        => _ => IO.pure(Seq(
            Command<TState>(nameof(HistoryBinding.Undo), history.Undo.Map(unit), s_options),
            Command<TState>(nameof(HistoryBinding.Redo), history.Redo.Map(unit), s_options),
            Command<TState>(nameof(HistoryBinding.Clear), history.Clear, s_options)));

    [Description("Back, Next and the presets by name. What others save, rename or delete shows while they are open")]
    public static Func<IO<Unit>, IO<Seq<Command<TState>>>> Presets<TState, T>(StateReading<Seq<PresetEntry<T>>> presets, Func<TState, T, bool> shown, Func<TState, T, Fin<TState>> apply)
        where TState : notnull where T : notnull {
        return refresh =>
            from first in presets.Read
            from listed in atomIO(first)
            from followed in HostEvent.Of(presets.Changed).PerTurn().Within(_ => presets.Read.Bind(latest => listed.SwapIO(_ => latest)).Map(unit) >> refresh)
            select Seq<Command<TState>>(
                Row.Change<TState>("Back", Stepped(listed, -1)).Styled(icon: s_presets.Drawn.ToOption()),
                Row.Change<TState>("Next", Stepped(listed, 1)).Styled(icon: s_presets.Drawn.ToOption()),
                (Row.Choose<TState, PresetEntry<T>>("Presets", _ => listed.Value, Applied) with {
                    Face = static (_, preset) => new Item<PresetEntry<T>>(preset.Name),
                    Identity = Some(static Key (PresetEntry<T> preset) => Item.KeyOf(preset.Id)),
                }).Styled(icon: s_presets.Drawn.ToOption()));

        Func<TState, Fin<TState>> Stepped(Atom<Seq<PresetEntry<T>>> listed, int steps)
            => state => PresetEntry.Stepped(listed.Value, listed.Value.Find(preset => preset.Value.Exists(value => shown(state, value))).Map(static preset => preset.Id), steps)
                .ToFin(Fault.Of(RhinoReason.Missing, typeof(T))).Bind(preset => Applied(state, preset));

        Fin<TState> Applied(TState state, PresetEntry<T> preset) => preset.Value.Bind(value => apply(state, value));
    }

    private static Command<TState> Command<TState>(string name, IO<Unit> run, IconResource icon) where TState : notnull => Row.Run<TState>(name, _ => run)
        .Styled(icon: icon.Drawn.ToOption());

    [Description("Rows as a list no longer divided, each under the rules of the groups it stood in, and a property named twice kept once")]
    internal static Seq<Row<TState>> Leaves<TState>(Seq<Row<TState>> rows) where TState : notnull {
        return toSeq(rows.Bind(static row => Under(row, static _ => true)).DistinctBy(static row => row.Key)).Strict();

        static Seq<Row<TState>> Under(Row<TState> row, Func<TState, bool> shown)
            => row is Group<TState> group
                ? group.Rows.Bind(inner => Under(inner, state => shown(state) && group.Shown(state)))
                : [row with { Shown = state => shown(state) && row.Shown(state) }];
    }

    private static IO<Mounted> Mount<TState>(RowScope scope, Seq<Group<TState>> declared, TimeProvider clock, StateSource<TState> state,
        Seq<Func<IO<Unit>, IO<Seq<Command<TState>>>>> commands)
        where TState : notnull
        => from control in use(() => new InterfaceControl(clock))
           from source in scope.Over(state)
           from refreshed in use(IO.lift(static () => Conduit.make(Buffer<Unit>.Newest(1))), static signal => signal.Complete())
           from edited in use(IO.lift(static () => Conduit.make(Buffer<Unit>.Newest(1))), static signal => signal.Complete())
           let tracked = source with {
               Changed = Source.merge(source.Changed, refreshed.Source),
               Write = commit => source.Write(commit) >> edited.Post(unit),
           }
           let groups = declared.IsEmpty ? Group.Derived<TState>() : declared
           let reset = Reset(groups)
           from host in use(ViewportPaneHost.Open(control.Host, scope.Document))
           from appearance in host.Appearance
           from store in use(tracked.Open(appearance.Format))
           from layout in IO.lift(() => scope.Settings.Map(node => Preference.Of(node,
               new Key.Named(nameof(SessionLayout)), new SessionLayout(new Key.Named(scope.Identity.Name))).State))
           from actions in commands.MapM(offered => offered(refreshed.Post(unit)))
           from session in use(new Interface<TState>(new Tool<TState>(scope.Identity.Name, groups) {
               Actions = actions.Flatten() + reset.Map(static commit => (Command<TState>)Row.Change<TState>(commit.Name, commit.Change)).ToSeq(),
           }) {
               Messages = Messages.Of(typeof(TState).Assembly) | Messages.Of(typeof(LocalText).Assembly),
           }.Open(host, store, layout, clock))
           select new Mounted(control) {
               Fills = true,
               Reread = refreshed.Post(unit),
               Reset = reset.Traverse(tracked.Write).As().Map(static _ => unit),
               Edited = HostEvent.Of(edited.Source),
               Scripted = doc => CommandRun.Edit(doc, scope.Identity.Name, tracked, static _ => [],
                   Leaves(groups.Map(static Row<TState> (held) => held) + actions.Flatten().Map(static Row<TState> (action) => action)), tracked.Write),
           };

    private static Option<Commit<TState>> Reset<TState>(Seq<Group<TState>> groups) where TState : notnull
        => Some(groups.Bind(static group => group.Preorder()).Choose(static row => row is Field<TState> field ? field.Property.Reset : None).Strict())
            .Filter(static steps => !steps.IsEmpty)
            .Map(static steps => new Commit<TState>(nameof(Mounted.Reset), state => steps.FoldM(state, static (held, step) => step(held)).As()));
}
