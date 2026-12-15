using System.Reflection;
using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Strip<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {

    // --- [STATE]

    private static readonly MethodInfo s_offered = ((Func<Offer<TState, object>, TState, Seq<Row<TState>>>)Offered).Method.GetGenericMethodDefinition();

    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Vertical;
    public Func<TState, Key, Option<string>> Badges { get; init; } = static (_, _) => None;

    // --- [DRAWING]

    public override View Drawn(Context context)
        => new View.Overflowing(Axis, Shown(Rows, State).Map(Button),
            hidden => new View.Opening(Glyphed(new View.Layers { Style = new(StyleRole.Overflow) }), new Lazy<View>(() => new Menu<TState>(Rows.Filter(row => hidden.Exists(key => key == Keyed(row))), State)))) {
            Style = new(StyleRole.Strip),
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = Axis },
        };

    private View Button(Row<TState> row)
        => Badged(row, Described(row, row switch {
            Field<TState, bool> flag => Flagged(flag, flag.Member.In(State)),
            Field<TState> field => Form.Control(field, State),
            Command<TState> command => Commanded(command),
            Display<TState> display => State.Targets.Head.Bind(state => display.View(state, None)).IfNone(() => new View.Layers()),
            Group<TState> group => Split(group),
        })) with {
            Key = Keyed(row),
        };

    private View Described(Row<TState> row, View control)
        => control with {
            Spoken = control.Spoken.Combine(Accessible.Derived with { Label = row.Name, Help = row.Help, Shortcut = row.Keys }),
            Behavior = control.Behavior with { Help = control.Behavior.Help || Helped(row.Help, row.Keys) },
        };

    private View Badged(Row<TState> row, View control)
        => State.Targets.Head.Bind(state => Badges(state, Keyed(row))).Match(
            Some: badge => (View)new View.Layers(control, new View.Stack(PhysicalAxis.Horizontal, new View.Text(badge) { Style = new(StyleRole.Badge) }) { Align = new UnitPoint(Fraction.MaxValue, Fraction.MinValue) }.Grown) {
                Spoken = control.Spoken,
            },
            None: () => control);

    private static View Flagged(Field<TState, bool> flag, Bound<bool> bound)
        => Glyphed(Glyph(flag)) with {
            Style = new(StyleRole.Button) { States = bound.Value.Exists(static on => on) ? [StyleState.Chosen] : bound.Settable ? [] : [StyleState.Disabled] },
            Behavior = Behavior.None with { Part = bound.Settable ? new Part.Press(_ => bound.Write(EditPhase.Commit, !bound.Value.IfNone(false))) : None },
            Spoken = Accessible.Derived with { Role = AccessRole.CheckBox, Expanded = bound.Value },
        };

    private View Commanded(Command<TState> command)
        => Offering(command, State).Match(
            Some: offered => (View)new View.Opening(Pressing(command, None), new Lazy<View>(() => new Menu<TState>(offered, State))),
            None: () => Pressing(command, Run(command, State)));

    private View Pressing(Command<TState> command, Option<IO<Unit>> run)
        => Glyphed(Glyph(command)) with {
            Style = new(StyleRole.Button) { States = Emphasized(command) + (Refusal(command, State).IsSome ? [StyleState.Disabled] : []) },
            Behavior = Behavior.None with {
                Part = run.Map(effect => (Part)new Part.Press(_ => effect)),
                Help = Refusal(command, State).Map(reason => Helped(Some(reason.Message), command.Keys).IfNone(() => new View.Text(reason.Message))),
            },
        };

    private View Split(Group<TState> group)
        => group.Rows.Choose(static row => row is Command<TState> command ? Some(command) : None).Head.Match(
            Some: first => (View)new View.Opening(Pressing(first, Run(first, State)), new Lazy<View>(() => new Menu<TState>(group.Rows, State))) { Trigger = new Trigger.Secondary() },
            None: () => new View.Opening(Glyphed(Glyph(group)), new Lazy<View>(() => new Menu<TState>(group.Rows, State))));

    private static View Glyphed(View face)
        => new View.Layers(face) {
            Style = new(StyleRole.Button),
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    private static View Glyph(Row<TState> row)
        => new View.Fitted(
            new View.Stack(PhysicalAxis.Horizontal, Icon(row).Map(static icon => (View)new View.Glyph(icon)).ToSeq() + row.Name.Map(static name => (View)new View.Text(name) { Role = TypeRole.Label }).ToSeq()),
            Icon(row).Map(static icon => (View)new View.Glyph(icon)).IfNone(() => new View.Text(row.Name.IfNone(string.Empty)) { Role = TypeRole.Label })) {
            Along = PhysicalAxis.Horizontal,
        };

    // --- [ROWS]

    internal static Seq<Row<TState>> Shown(Seq<Row<TState>> rows, Snapshot<TState> state) => rows.Filter(row => state.Targets.Head.Map(row.Shown).IfNone(true));

    internal static Option<View> Helped(Option<string> help, Option<Shortcut> keys)
        => (help, keys) switch {
            ( { IsNone: true }, { IsNone: true }) => None,
            _ => Some<View>(new View.Stack(PhysicalAxis.Horizontal,
                help.Map(static text => (View)new View.Text(text) { Role = TypeRole.Note }).ToSeq() + keys.Map(static chord => (View)new View.Text(chord.Spelled) { Style = new(StyleRole.Keycap) }).ToSeq())),
        };

    internal static Option<Icon> Icon(Row<TState> row) => row.Icon || row.Name.Bind(name => Media.Icon.Embedded(typeof(TState).Assembly, name).ToOption());

    internal static Key Keyed(Row<TState> row)
        => row switch {
            Field<TState> field => field.Property.Key,
            Command<TState> or Display<TState> or Group<TState> => new Key.Named(row.Name.IfNone(string.Empty)),
        };

    // --- [COMMANDS]

    internal static Option<Error> Refusal(Command<TState> command, Snapshot<TState> state)
        => state.Targets.Head.ToFin(Fault.Of(UIReason.Missing, typeof(TState))).Bind(command.Ready).Match(Succ: static _ => Option<Error>.None, Fail: static error => error);

    internal static HashSet<StyleState> Emphasized(Command<TState> command)
        => command.Emphasis.Map<HashSet<StyleState>>(standard: [], primary: [StyleState.Primary], destructive: [StyleState.Destructive]);

    internal static Option<IO<Unit>> Run(Command<TState> command, Snapshot<TState> state)
        => Refusal(command, state).IsSome
            ? None
            : command switch {
                Change<TState> change => Some(state.Edited(Whole(command), new Edit<TState>(EditPhase.Commit, change.Apply))),
                Effect<TState> effect => state.Targets.Traverse(effect.Run).As().ToOption().Map(static runs => runs.MapM(static run => run).Map(static _ => unit)),
                _ => None,
            };

    internal static Option<Seq<Row<TState>>> Offering(Command<TState> command, Snapshot<TState> state)
        => (command.GetType(), state.Targets.Head) switch {
            ( { IsGenericType: true } type, { IsSome: true } held) when type.GetGenericTypeDefinition() == typeof(Offer<,>)
                => held.Bind(target => s_offered.MakeGenericMethod(type.GenericTypeArguments[1]).Invoke(null, [command, target]) is Seq<Row<TState>> rows ? Some(rows) : None),
            _ => None,
        };

    internal static Property<TState> Whole(Row<TState> row) => Property.Of<TState, TState>(static state => state) with { Key = Keyed(row), Name = row.Name.IfNone(string.Empty) };

    private static Seq<Row<TState>> Offered<T>(Offer<TState, T> offer, TState state) where T : notnull
        => offer.Offered(state).Map(value => Changed(offer, offer.Face(state, value), value));

    private static Row<TState> Changed<T>(Offer<TState, T> offer, Item<T> face, T value) where T : notnull
        => new Change<TState>(held => offer.Apply(held, value)) { Name = face.Name, Icon = face.Icon, Help = face.Note };
}
