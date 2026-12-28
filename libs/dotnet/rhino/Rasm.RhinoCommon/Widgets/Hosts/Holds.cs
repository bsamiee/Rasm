using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.Input;
using Rhino.UI;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class EditSamples(Func<IO<Unit>, IO<Unit>> together, Func<EditSamples.Stage, Seq<(Key Key, Seq<double> Values)>, IO<Unit>>? sent = null) {
    internal enum Stage { Initial, Requested, Released }

    private readonly Ref<(object? Owner, HashMap<Key, Seq<double>> Initial, HashMap<Key, Seq<double>> Requested)> _values =
        Ref<(object? Owner, HashMap<Key, Seq<double>> Initial, HashMap<Key, Seq<double>> Requested)>(default);

    internal IO<Unit> Together(IO<Unit> edits) => together(edits);

    internal ScalarScope Scoped(ScalarScope resting, object? owner = null)
        => resting with {
            InitialComponent = (bound, index) => At(Owned(owner).Initial, resting, bound, index),
            RequestedComponent = (bound, index) => At(Owned(owner).Requested, resting, bound, index),
        };

    internal IO<Unit> Started(Seq<WidgetPart> parts, object owner)
        => from candidates in IO.lift(() => InitialSamples(parts))
           let seeded = toHashMap(candidates)
           from prior in _values.Exchange(held => ReferenceEquals(held.Owner, owner)
               ? (owner, Added(held.Initial, candidates), Added(held.Requested, candidates))
               : (owner, seeded, seeded))
           from published in when(!ReferenceEquals(prior.Owner, owner) && !prior.Initial.IsEmpty, Send(Stage.Released, [])).As()
               >> Send(Stage.Initial, ReferenceEquals(prior.Owner, owner)
                   ? candidates.Filter(row => !prior.Initial.ContainsKey(row.Key)) : candidates)
           select unit;

    internal IO<Unit> Requested(object owner, Seq<(Key Key, Seq<double> Values)> batch)
        => batch.IsEmpty ? unitIO :
            from updates in IO.lift(() => toSeq(batch.Rev().DistinctBy(static row => row.Key)).Rev().Strict())
            from prior in _values.Exchange(held => ReferenceEquals(held.Owner, owner)
                ? (owner, held.Initial, updates.Filter(row => held.Initial.ContainsKey(row.Key))
                    .Fold(held.Requested, static (requested, row) => requested.AddOrUpdate(row.Key, row.Values)))
                : held)
            from holding in IO.lift(Fault.Unless(ReferenceEquals(prior.Owner, owner), RhinoReason.Declined, updates.Map(static row => row.Key)))
            from published in Send(Stage.Requested, updates.Filter(row => prior.Initial.ContainsKey(row.Key)))
            select unit;

    internal IO<bool> Release(object owner)
        => _values.Exchange(held => ReferenceEquals(held.Owner, owner) ? default : held).Bind(prior => ReferenceEquals(prior.Owner, owner)
            ? when(!prior.Initial.IsEmpty, Send(Stage.Released, [])).As().Map(static _ => true) : IO.pure(value: false));

    private (HashMap<Key, Seq<double>> Initial, HashMap<Key, Seq<double>> Requested) Owned(object? owner)
        => _values.Value is var held && (owner is null || ReferenceEquals(held.Owner, owner)) ? (held.Initial, held.Requested) : default;

    private IO<Unit> Send(Stage stage, Seq<(Key Key, Seq<double> Values)> batch)
        => sent is not null && (stage is Stage.Released || !batch.IsEmpty) ? sent(stage, batch) : unitIO;

    private static HashMap<Key, Seq<double>> Added(HashMap<Key, Seq<double>> values, Seq<(Key Key, Seq<double> Values)> rows)
        => rows.Fold(values, static (held, row) => held.TryAdd(row.Key, row.Values));

    private static Seq<(Key Key, Seq<double> Values)> InitialSamples(Seq<WidgetPart> parts)
        => toSeq(parts.Bind(static part => part.Input switch {
            PartInput.Hold { Drag: var drag } => drag.Motions.Map(static motion => motion.By) + drag.Joins.Map(static joined => joined.Of) + drag.Pressure.ToSeq(),
            PartInput.Choose { Of: var bound } => Seq(bound),
            PartInput.Passive or PartInput.Press or PartInput.Enclose or PartInput.Carry => [],
        }).Choose(static bound => BoundComponents.For(bound).ToOption().Map(codec => (bound.Key, codec.Values)))
            .DistinctBy(static row => row.Key)).Strict();

    private static double At(HashMap<Key, Seq<double>> values, ScalarScope resting, Bound bound, int index)
        => values.Find(bound.Key).Bind(parts => parts.At(index)).IfNone(() => resting.Component(bound, index));
}

internal sealed record PartHold(WidgetPart Part, ScalarScope Scope, Point3d Anchor, EditSamples Samples, object Owner) {
    private static readonly Drag s_still = new();

    internal Option<(Guid Viewport, Point2d Client, double Dpi, Option<Point3d> Surface)> Contact { get; init; }
    internal Option<SolvedTheme> Theme { get; init; }
    internal Option<Bound> Value { get; init; } = Part.Input.Held;

    private Drag Drag => Part.Input is PartInput.Hold hold ? hold.Drag : s_still;

    internal IO<Unit> Started => Samples.Started([Part], Owner);

    internal IO<Unit> Moved(Point3d to, EditPhase phase) => Drag.Moved(this, to, phase);

    internal IO<Unit> Released => Samples.Release(Owner).Map(unit);

    internal IO<Unit> Cancelled => Samples.Together(Moved(Anchor, EditPhase.Cancel)).Ensuring(Released);

    internal Fin<Seq<StagedEdit>> Prepared(Point3d to)
        => Part.Input is PartInput.Hold ? Drag.Prepared(this, to) : Fault.Of(RhinoReason.Mismatched, Part.StableTarget);

    internal IO<(PointRequest Request, Func<PointPick, IO<Unit>> Commit)> Requested(RhinoDoc doc, bool onMouseUp)
        => Part.Input is PartInput.Hold ? Drag.Requested(this, doc, onMouseUp) : IO.fail<(PointRequest, Func<PointPick, IO<Unit>>)>(Fault.Of(RhinoReason.Missing, Value.Map(static value => value.Key)));

    internal Prompt<T> Typed<T>(Prompt<T> prompt, Func<IO<Unit>, IO<T>> accept)
        => prompt.Accepts(GetResult.Number) ? prompt : Value.Map(value => value.Read(new TypedNumber<T>(value, prompt,
            number => accept(Samples.Together(Drag.Entered(this, value, number)))))).IfNone(prompt);

    private sealed record TypedNumber<T>(Bound Value, Prompt<T> Prompt, Func<double, IO<T>> Accept) : IShapeReader<Prompt<T>> {
        public Prompt<T> Read<TValue>() where TValue : notnull
            => Value is Bound<TValue> { Settable: true } typed && typed.InBaseCoordinates() is { Domain: Domain<TValue>.Measured domain } basis
                && BoundComponents.For(typed).ToOption().Exists(static codec => codec.Count is 1)
                ? Prompt.OnTyped(domain, value => IO.lift(() => typed.FromBaseCoordinates(value).Bind(number =>
                    Domain.Number(number).ToFin(Fault.Of(RhinoReason.Unsupported, Value.Key)))).Bind(Accept), basis.Value)
                : Prompt;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Holds {
    private static readonly Atom<HashMap<object, uint>> s_holders = Atom(HashMap<object, uint>());

    internal static bool Follows(PartInput input) => input is PartInput.Hold or PartInput.Enclose or PartInput.Carry;

    internal static IO<Unit> Began(object holder, uint document) => s_holders.SwapIO(held => held.AddOrUpdate(holder, document)).Map(unit);

    internal static IO<Unit> Ended(object holder) => s_holders.SwapIO(held => held.Remove(holder)).Map(unit);

    internal static IO<T> While<T>(RhinoDoc doc, IO<T> work)
        => IO.lift(static () => new object()).Bind(holder => (Began(holder, doc.RuntimeSerialNumber) >> work).Ensuring(Ended(holder)));

    internal static HostEvent<bool> In(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        HostEvent<bool> held = HostEvent.Of(s_holders).Choose(holders => Some(holders.Values.Any(document => document == serial)))
            .Distinct(static _ => unit, static holding => holding);
        return new(nameof(ShownWidget.Holding), deliver => Scopes.Attached(held.Subscribe(deliver).Bind(_ => Gumball(doc))));
    }

    private static IO<Unit> Gumball(RhinoDoc doc)
        => from holder in Scopes.Acquired(IO.lift(static () => new object()), Ended)
           from followed in Pointer.Events.In(doc).Choose(mouse => mouse.Kind switch {
               MouseEventKind.Down => Conversions.Present(mouse.Args.MouseButton is MouseButton.Left && mouse.Args.IsOverGumball(), Began(holder, doc.RuntimeSerialNumber)),
               MouseEventKind.Up or MouseEventKind.EndUp => Some(Ended(holder)),
               MouseEventKind.Move when s_holders.Value.ContainsKey(holder)
                   => Some(HeldKeys.Read.Bind(keys => unless(keys.HasFlag(HeldKey.LeftButton), Ended(holder)).As())),
               _ => None,
           }).Within(static change => change)
           select followed;
}
