using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class EditSamples(Func<EditSamples.Stage, Seq<(Key Key, Seq<double> Values)>, IO<Unit>>? sent = null) {
    internal enum Stage { Initial, Requested, Released }

    private readonly Ref<(object? Owner, HashMap<Key, Seq<double>> Initial, HashMap<Key, Seq<double>> Requested)> _values =
        Ref<(object? Owner, HashMap<Key, Seq<double>> Initial, HashMap<Key, Seq<double>> Requested)>(default);

    internal ScalarScope Scoped(ScalarScope resting, object? owner = null)
        => resting with {
            InitialComponent = Some<Func<Bound, int, double>>((bound, index) => At(Owned(owner).Initial, resting, bound, index)),
            RequestedComponent = Some<Func<Bound, int, double>>((bound, index) => At(Owned(owner).Requested, resting, bound, index)),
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

    internal Option<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>> Feedback(object owner)
        => Some<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>>(batch => batch.IsEmpty ? unitIO :
            from updates in IO.lift(() => toSeq(batch.Rev().DistinctBy(static row => row.Key)).Rev().Strict())
            from prior in _values.Exchange(held => ReferenceEquals(held.Owner, owner)
                ? (owner, held.Initial, updates.Filter(row => held.Initial.ContainsKey(row.Key))
                    .Fold(held.Requested, static (requested, row) => requested.AddOrUpdate(row.Key, row.Values)))
                : held)
            from published in ReferenceEquals(prior.Owner, owner)
                ? Send(Stage.Requested, updates.Filter(row => prior.Initial.ContainsKey(row.Key))) : unitIO
            select unit);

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
