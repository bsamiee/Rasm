using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.Skia.Controls.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CommandState<TState> where TState : notnull {
    public sealed record Executable(IO<Unit> Run) : CommandState<TState> {
        public Option<IO<Unit>> Preview { get; init; }
    }

    public sealed record Offered(Seq<Row<TState>> Choices) : CommandState<TState>;

    public sealed record Refused(Error Reason) : CommandState<TState>;

    private protected CommandState() { }

    public bool IsEnabled => this is not Refused;

    public Option<Error> Refusal
        => this switch {
            Refused { Reason: var reason } => reason,
            Executable or Offered => None,
        };

    public Option<IO<Unit>> Action
        => this switch {
            Executable { Run: var run } => run,
            Offered or Refused => None,
        };

    public Option<IO<Unit>> PreviewAction
        => this switch {
            Executable { Preview: var preview } => preview,
            Offered or Refused => None,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CommandState {
    private static class Preview<TState> where TState : notnull {
        internal static readonly Property<TState> s_property = new Property<TState, Unit>(s_previewKey, nameof(EditPhase.Preview), static _ => None);
    }

    private sealed record Resolver<TState>(Snapshot<TState> State, Option<Property<TState>> Member, Seq<TState> Targets) : CommandReader<TState, CommandState<TState>> where TState : notnull {
        public override CommandState<TState> Read(Command<TState>.Change change) {
            Key key = (change.Key || Member.Map(static member => member.Key)).IfNone(Slots.Handle);
            Property<TState> owner = Member.IfNone(() => new Property<TState, Unit>(key, change.Name.IfNone(nameof(Command<>.Change)), static _ => None));
            Property<TState, Unit> preview = new(s_previewKey.Under(owner.Key), owner.Name, static _ => None);
            return (from unlocked in Unlocked(State, owner.Key, key)
                    from ready in Ready(Targets, change.Ready)
                    select (CommandState<TState>)new CommandState<TState>.Executable(State.Edited(owner, new Edit<TState>(EditPhase.Commit, change.Apply) { Fields = [s_previewKey, key] })) {
                        Preview = State.Edited(preview, new Edit<TState>(EditPhase.Preview, change.Apply) { Fields = [s_previewKey, s_previewKey.Under(key)] }),
                    }).IfFail(static error => new CommandState<TState>.Refused(error));
        }

        public override CommandState<TState> Read(Command<TState>.Run effect)
            => Targets.TraverseM(effect.Effect).As()
                .Map(static CommandState<TState> (runs) => new CommandState<TState>.Executable(runs.IterM(identity)))
                .IfFail(static error => new CommandState<TState>.Refused(error));

        public override CommandState<TState> Read<T>(Command<TState>.Choose<T> offer)
            => OfferedRows(offer, State, Member).Map(static CommandState<TState> (rows) => new CommandState<TState>.Offered(rows))
                .IfFail(static error => new CommandState<TState>.Refused(error));
    }

    private sealed record Offers<TState>(Snapshot<TState> State) : CommandReader<TState, Option<Seq<Row<TState>>>> where TState : notnull {
        public override Option<Seq<Row<TState>>> Read(Command<TState>.Change change) => None;

        public override Option<Seq<Row<TState>>> Read(Command<TState>.Run effect) => None;

        public override Option<Seq<Row<TState>>> Read<T>(Command<TState>.Choose<T> offer) => OfferedRows(offer, State).ToOption();
    }

    private static readonly Key.Path s_previewKey = new([Slots.Handle, new Key.Named(nameof(EditPhase.Preview))]);

    internal static Snapshot<Unit> Stateless { get; } = new([unit], static (_, _) => unitIO);

    public static CommandState<TState> Resolve<TState>(Command<TState> command, Snapshot<TState> state, Option<Property<TState>> member = default) where TState : notnull {
        Seq<TState> targets = Targets(state);
        return targets.IsEmpty
            ? new CommandState<TState>.Refused(Fault.Of(SkiaReason.Missing, typeof(TState)))
            : command.Read(new Resolver<TState>(state, member, targets));
    }

    internal static Seq<(Key Key, string Name, IO<Unit> Run)> Named(Seq<Command<Unit>> commands)
        => commands.Map(static (command, index) => (Command: command, Key: command.Key.IfNone(() => new Key.Position((uint)index))))
            .Filter(static held => held.Command.Shown(unit))
            .Choose(static held => from name in held.Command.Name
                                   from run in Resolve(held.Command, Stateless).Action
                                   select (held.Key, name, run)).Strict();

    public static IO<Unit> CancelPreview<TState>(Snapshot<TState> state) where TState : notnull
        => state.Edited(Preview<TState>.s_property, new Edit<TState>(EditPhase.Cancel, static target => target));

    internal static Option<Seq<Row<TState>>> ChoicesFor<TState>(Command<TState> command, Snapshot<TState> state) where TState : notnull => command.Read(new Offers<TState>(state));

    internal static Seq<TState> Targets<TState>(Snapshot<TState> state) where TState : notnull
        => PreviewHeld(state) ? state.Committed : state.Targets;

    internal static bool PreviewHeld<TState>(Snapshot<TState> state) where TState : notnull
        => state.Held.Exists(static key => key is Key.Path path && path.Segments.AsSpan().EndsWith(s_previewKey.Segments.AsSpan()));

    internal static Fin<Seq<(T Value, Item<T> Face, Command<TState>.Change Command)>> Candidates<TState, T>(
        Command<TState>.Choose<T> offer, Snapshot<TState> state, Option<Property<TState>> member = default) where TState : notnull where T : notnull {
        Seq<TState> targets = Targets(state);
        Key ownerKey = (member.Map(static property => property.Key) || offer.Key).IfNone(Slots.Handle);
        Key offerKey = offer.Key.Map(key => key.Within(ownerKey) ? key : key.Under(ownerKey)).IfNone(ownerKey);
        Error missing = Fault.Of(SkiaReason.Missing, typeof(T));
        return from target in targets.Head.ToFin(Fault.Of(SkiaReason.Missing, typeof(TState)))
               from unlocked in Unlocked(state, ownerKey, offerKey)
               let ordered = offer.Offered(target).Distinct().Strict()
               let common = targets.Tail.FoldWhile(toHashSet(ordered), (items, held) => items.Intersect(offer.Offered(held)), static step => !step.State.IsEmpty)
               let presented = ordered.Map(static (value, index) => (Value: value, Index: index)).Filter(item => common.Contains(item.Value))
                   .Map(item => (item.Value, item.Index, Face: offer.Face(target, item.Value)))
                   .Filter(static item => !item.Face.Omitted)
                   .Map(item => (item.Value, item.Face, item.Index, Command: offer.Choice(item.Value, item.Face, offerKey, (uint)item.Index))).Strict()
               let distinct = offer.Identity.IsNone || toHashSet(presented.Map(static item => item.Command.Key)).Count == presented.Count
               let choices = presented.Map(item => (item.Value, item.Face, Command: distinct ? item.Command
                   : item.Command with { Key = new Key.Ordinal((uint)item.Index).Under(offerKey) })).Strict()
               from ready in choices.FoldWhile(Fin.Fail<Unit>(missing),
                   (held, choice) => held | Unlocked(state, choice.Command.Key.IfNone(offerKey), offerKey)
                       .Bind(_ => Ready(targets, candidate => offer.Apply(candidate, choice.Value).Map(static _ => unit))), static step => step.State.IsFail)
               select choices;
    }

    private static Fin<Seq<Row<TState>>> OfferedRows<TState, T>(Command<TState>.Choose<T> offer, Snapshot<TState> state, Option<Property<TState>> member = default)
        where TState : notnull where T : notnull
        => Candidates(offer, state, member).Map(choices => GroupedBySection(choices.Map(choice => (
            Scope: Option<Key>.None,
            choice.Face.Section,
            Row: (Row<TState>)choice.Command with { Name = choice.Face.In(state.Format.Culture).Name }))));

    internal static Seq<Row<TState>> GroupedBySection<TState>(Seq<(Option<Key> Scope, Option<string> Section, Row<TState> Row)> entries) where TState : notnull
        => toSeq(entries.GroupAdjacent(static entry => (entry.Scope, entry.Section), static entry => entry.Row)).Bind(static group => group.Key switch {
            ( { IsNone: true }, { IsNone: true }) => toSeq(group),
            (var scope, var title) => Seq<Row<TState>>(new Group<TState>(toSeq(group)) { Key = scope, Name = title }),
        }).Strict();

    private static Fin<Unit> Unlocked<TState>(Snapshot<TState> state, Key owner, Key command) where TState : notnull
        => Fault.Unless(!state.Locked.Exists(locked => owner.Within(locked) || command.Within(locked)), EditingReason.ReadOnly, owner);

    private static Fin<Unit> Ready<TState>(Seq<TState> targets, Func<TState, Fin<Unit>> ready) where TState : notnull
        => targets.FoldM(unit, (_, target) => ready(target)).As();
}
