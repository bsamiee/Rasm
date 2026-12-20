using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class EditSamples(Func<EditSamples.Stage, Seq<(Key Key, Seq<double> Values)>, IO<Unit>>? sent = null) {
    internal enum Stage { Initial, Requested, Released }

    private readonly Ref<(HashMap<Key, Seq<double>> Initial, HashMap<Key, Seq<double>> Requested)> _values = Ref((HashMap<Key, Seq<double>>(), HashMap<Key, Seq<double>>()));

    internal ScalarScope Scoped(ScalarScope resting)
        => resting with {
            InitialComponent = Some<Func<Bound, int, double>>((bound, index) => At(_values.Value.Initial, resting, bound, index)),
            RequestedComponent = Some<Func<Bound, int, double>>((bound, index) => At(_values.Value.Requested, resting, bound, index)),
        };

    internal IO<Unit> Started(Seq<WidgetPart> parts)
        => from before in _values.Exchange(held => (Bindings(parts).Fold(held.Initial, static (initial, bound) => initial.ContainsKey(bound.Key) ? initial
                : BoundComponents.For(bound).ToOption().Map(codec => initial.Add(bound.Key, codec.Values)).IfNone(initial)), held.Requested))
           from current in _values.ValueIO
           from published in Send(Stage.Initial, Entries(current.Initial).Filter(row => !before.Initial.ContainsKey(row.Key)))
           select unit;

    internal Option<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>> Feedback
        => Some<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>>(batch =>
            from before in _values.ValueIO
            let latest = batch.Filter(row => before.Initial.ContainsKey(row.Key))
                .Fold(HashMap<Key, Seq<double>>(), static (requested, row) => requested.AddOrUpdate(row.Key, row.Values))
            let kept = Entries(latest)
            from current in _values.Exchange(held => (held.Initial, kept.Fold(held.Requested, static (requested, row) => requested.AddOrUpdate(row.Key, row.Values))))
            from published in Send(Stage.Requested, kept)
            select unit);

    internal IO<Unit> Released => _values.Exchange(static _ => default).Bind(held => when(!held.Initial.IsEmpty, Send(Stage.Released, [])).As());

    private IO<Unit> Send(Stage stage, Seq<(Key Key, Seq<double> Values)> batch)
        => sent is not null && (stage == Stage.Released || !batch.IsEmpty) ? sent(stage, batch) : unitIO;

    private static Seq<(Key Key, Seq<double> Values)> Entries(HashMap<Key, Seq<double>> values)
        => toSeq(values.AsIterable()).Map(static row => (row.Key, row.Value));

    private static Seq<Bound> Bindings(Seq<WidgetPart> parts)
        => parts.Bind(static part => part.Input switch {
            PartInput.Hold { Drag: var drag } => drag.Motions.Map(static motion => motion.By) + drag.Joins.Map(static joined => joined.Of) + drag.Pressure.ToSeq(),
            PartInput.Choose { Of: var bound } => Seq(bound),
            PartInput.Passive or PartInput.Press or PartInput.Enclose or PartInput.Carry => [],
        });

    private static double At(HashMap<Key, Seq<double>> values, ScalarScope resting, Bound bound, int index)
        => values.Find(bound.Key).Bind(parts => parts.At(index)).IfNone(() => resting.Component(bound, index));
}
