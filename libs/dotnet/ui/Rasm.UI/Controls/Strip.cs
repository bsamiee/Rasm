using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Strip<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {

    // --- [STATE]

    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Vertical;
    public Func<TState, Key, Option<string>> Badges { get; init; } = static (_, _) => None;

    // --- [DRAWING]

    public override View Drawn(Context context)
        => new View.Overflowing(Axis, Shown(Rows, State).Map(Button),
            hidden => new View.Opening(Glyphed(new View.Layers { Style = new(StyleRole.Overflow) }), new Lazy<View>(() => new Menu<TState>(Shown(Rows, State).Filter(row => hidden.Exists(key => key == row.Key)), State)))) {
            Style = new(StyleRole.Strip),
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = Axis },
        };

    private View Button(Row<TState> row)
        => Badged(row, Described(row, row switch {
            Field<TState, bool> flag => Flagged(flag, flag.Member.In(State)),
            Field<TState> field => Form.Control(field, State),
            Command<TState> command => Offering(command, State).Fold(Pressing(command, Ran(command, State)), (face, offered) => new View.Opening(face, new Lazy<View>(() => new Menu<TState>(offered, State)))),
            Display<TState> display => State.Targets.Head.Bind(state => display.View(state, None)).IfNone(() => new View.Layers()),
            Group<TState> group => Divided(group),
        })) with {
            Key = row.Key,
        };

    private static View Described(Row<TState> row, View control)
        => control with {
            Spoken = control.Spoken.Combine(Accessible.Derived with { Label = row.Name, Help = row.Help, Shortcut = row.Keys }),
            Behavior = control.Behavior with { Help = control.Behavior.Help || Helped(row.Help, row.Keys) },
        };

    private View Badged(Row<TState> row, View control)
        => State.Targets.Head.Bind(state => Badges(state, row.Key)).Match(
            Some: badge => (View)new View.Layers(control, new View.Stack(PhysicalAxis.Horizontal, new View.Text(badge) { Style = new(StyleRole.Badge) }) { Align = new UnitPoint(Fraction.MaxValue, Fraction.MinValue) }.Grown) {
                Spoken = control.Spoken.Combine(Accessible.Derived with { Label = string.Join(' ', row.Name.ToSeq().Add(badge)) }),
            },
            None: () => control);

    private static View Flagged(Field<TState, bool> flag, Bound<bool> bound)
        => Glyphed(Glyph(flag)) with {
            Style = new(StyleRole.Button) { States = bound.Value.Exists(static on => on) ? [StyleState.Chosen] : bound.Settable ? [] : [StyleState.Disabled] },
            Behavior = Behavior.None with { Part = bound.Settable ? new Part.Press(_ => bound.Write(EditPhase.Commit, !bound.Value.IfNone(false))) { Reset = bound.Reset } : None },
            Spoken = Accessible.Derived with { Role = AccessRole.CheckBox, Expanded = bound.Value },
        };

    private static View Pressing(Command<TState> command, Fin<Option<IO<Unit>>> ran)
        => Glyphed(Glyph(command)) with {
            Style = new(StyleRole.Button) { States = Emphasized(command) + (ran.IsFail ? [StyleState.Disabled] : []) },
            Behavior = Behavior.None with {
                Part = ran.ToOption().Bind(static run => run).Map(static effect => (Part)new Part.Press(_ => effect)),
                Help = ran.Match(Succ: static _ => Option<View>.None, Fail: reason => Helped(Some(reason.Message), command.Keys)),
            },
        };

    private View Divided(Group<TState> group)
        => group.Rows.Choose(static Option<Command<TState>> (row) => row switch {
            Command<TState> command => Some(command),
            Field<TState> or Display<TState> or Group<TState> => None,
        }).Head.Match(
            Some: first => new View.Opening(Pressing(first, Ran(first, State)), new Lazy<View>(() => new Menu<TState>(group.Rows, State))) { Trigger = new Trigger.Secondary() },
            None: () => new View.Opening(Glyphed(Glyph(group)), new Lazy<View>(() => new Menu<TState>(group.Rows, State))));

    private static View Glyphed(View face)
        => new View.Layers(face) {
            Style = new(StyleRole.Button),
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    private static View Glyph(Row<TState> row) => Faced(row.Icon.Map(static icon => (View)new View.Glyph(icon)), row.Name.Map(static name => (View)new View.Text(name) { Role = TypeRole.Label }));

    private static View Faced(Option<View> icon, Option<View> label)
        => new View.Fitted(new View.Stack(PhysicalAxis.Horizontal, icon.ToSeq() + label.ToSeq()), (icon || label).IfNone(() => new View.Layers())) {
            Along = PhysicalAxis.Horizontal,
        };

    private static Option<View> Helped(Option<string> help, Option<Shortcut> keys)
        => help.IsSome || keys.IsSome
            ? Some<View>(new View.Stack(PhysicalAxis.Horizontal,
                help.Map(static text => (View)new View.Text(text) { Role = TypeRole.Note }).ToSeq() + keys.Map(static chord => (View)new View.Text(chord.Spelled) { Style = new(StyleRole.Keycap) }).ToSeq()))
            : None;

    // --- [ROWS]

    internal static Seq<Row<TState>> Shown(Seq<Row<TState>> rows, Snapshot<TState> state) => rows.Filter(row => state.Targets.ForAll(row.Shown));

    // --- [COMMANDS]

    internal static Option<Error> Refusal(Command<TState> command, Snapshot<TState> state) => Ran(command, state).Match(Succ: static _ => Option<Error>.None, Fail: static error => error);

    internal static HashSet<StyleState> Emphasized(Command<TState> command)
        => command.Emphasis.Map<HashSet<StyleState>>(standard: [], primary: [StyleState.Primary], destructive: [StyleState.Destructive]);

    internal static Option<IO<Unit>> Run(Command<TState> command, Snapshot<TState> state) => Ran(command, state).ToOption().Bind(static run => run);

    internal static Option<Seq<Row<TState>>> Offering(Command<TState> command, Snapshot<TState> state) => state.Targets.Head.Bind(target => command.Read(new Offerings(target)));

    private static Fin<Option<IO<Unit>>> Ran(Command<TState> command, Snapshot<TState> state)
        => state.Targets.Head.ToFin(Fault.Of(UIReason.Missing, typeof(TState))).Bind(command.Ready).Map(_ => command.Read(new Running(state)));

    private sealed record Offerings(TState Target) : CommandReader<TState, Option<Seq<Row<TState>>>> {
        public override Option<Seq<Row<TState>>> Read(Change<TState> change) => None;

        public override Option<Seq<Row<TState>>> Read(Effect<TState> effect) => None;

        public override Option<Seq<Row<TState>>> Read<T>(Offer<TState, T> offer)
            => Some(offer.Offered(Target)
                .Map(value => (Value: value, Face: offer.Face(Target, value)))
                .Map(offered => (Row<TState>)new Change<TState>(held => offer.Apply(held, offered.Value)) { Name = offered.Face.Name, Icon = offered.Face.Icon, Help = offered.Face.Note }));
    }

    private sealed record Running(Snapshot<TState> State) : CommandReader<TState, Option<IO<Unit>>> {
        public override Option<IO<Unit>> Read(Change<TState> change)
            => Some(State.Edited(Property.Of<TState, TState>(static held => held) with { Key = change.Key, Name = change.Name.IfNone(string.Empty) }, new Edit<TState>(EditPhase.Commit, change.Apply)));

        public override Option<IO<Unit>> Read(Effect<TState> effect) => State.Targets.Traverse(effect.Run).As().ToOption().Map(static runs => runs.MapM(static run => run).Map(static _ => unit));

        public override Option<IO<Unit>> Read<T>(Offer<TState, T> offer) => None;
    }
}
