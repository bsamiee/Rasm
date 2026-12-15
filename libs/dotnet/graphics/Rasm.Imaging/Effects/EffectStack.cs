using System.Text.Json;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Traversals;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StoredEffect(Guid Id, Guid Kind, int At, bool On, float Mix, JsonElement State, Error Reason);

public closed record EffectEdit {
    public sealed record Insert(Effect Effect, Option<int> At = default) : EffectEdit;
    public sealed record Remove(Guid Effect) : EffectEdit;
    public sealed record Move(Guid Effect, int To) : EffectEdit;
    public sealed record Replace(Effect Effect) : EffectEdit;
}

public sealed record EffectStack {
    private EffectStack(Seq<Effect> effects, Seq<StoredEffect> unread)
        => (Effects, Unread, Needs) = (effects, unread, effects.Filter(static effect => effect.Runs).Fold(EffectNeeds.None, static (needs, effect) => needs + effect.Needs));

    public static EffectStack Empty { get; } = new([], []);

    public Seq<Effect> Effects { get; }
    public Seq<StoredEffect> Unread { get; }
    public EffectNeeds Needs { get; }

    // --- [EDITS]

    public static Fin<EffectStack> Validated(Seq<Effect> effects, Seq<StoredEffect> unread = default)
        => toSeq((effects.Map(static effect => effect.Id) + unread.Map(static stored => stored.Id)).CountBy(static id => id).Where(static held => held.Value > 1)) switch {
            [] => new EffectStack(toSeq(effects.OrderBy(static effect => effect.Kind.Stage)).Strict(), unread),
            [var repeated, ..] => Fault.Of(ImagingReason.Repeated, repeated.Key),
        };

    public Option<Effect> Find(Guid effect) => Effects.Find(held => held.Id == effect);

    public Fin<EffectStack> Applied(params Seq<EffectEdit> edits)
        => edits.FoldM(this, static (stack, edit) => edit switch {
            EffectEdit.Insert { Effect: var effect, At: var at } => at.IfNone(stack.Effects.Count) switch {
                >= 0 and var index when index <= stack.Effects.Count => Validated(stack.Effects.Take(index).Add(effect) + stack.Effects.Skip(index), stack.Unread),
                var index => Fault.Of(ImagingReason.Range, index),
            },
            EffectEdit.Remove { Effect: var id } => (stack.Effects.Filter(held => held.Id != id), stack.Unread.Filter(held => held.Id != id)) switch {
                var (effects, unread) when effects.Count + unread.Count < stack.Effects.Count + stack.Unread.Count => Validated(effects, unread),
                _ => Fault.Of(ImagingReason.Missing, id),
            },
            EffectEdit.Move { Effect: var id, To: var to } =>
                from effect in stack.Find(id).ToFin(Fault.Of(ImagingReason.Missing, id))
                let rest = stack.Effects.Filter(held => held.Id != id)
                let first = rest.TakeWhile(held => held.Kind.Stage < effect.Kind.Stage).Count
                from _ in Fault.Unless(to >= first && to <= first + rest.Filter(held => held.Kind.Stage == effect.Kind.Stage).Count, ImagingReason.Range, to)
                from moved in Validated(rest.Take(to).Add(effect) + rest.Skip(to), stack.Unread)
                select moved,
            EffectEdit.Replace { Effect: var effect } => stack.Find(effect.Id).ToFin(Fault.Of(ImagingReason.Missing, effect.Id))
                .Bind(_ => Validated(stack.Effects.Map(held => held.Id == effect.Id ? effect : held), stack.Unread)),
        }).As();

    // --- [GRAPH]

    public IO<EffectGraph> Graph(PixelPass input, EffectContext context, EffectFiles files)
        => from unread in IO.lift(Unread.Find(static stored => stored.On && stored.Mix is not 0f).Match(Some: static stored => Fin.Fail<Unit>(stored.Reason), None: static () => Fin.Succ(unit)))
           from images in Needs.Images.MapM(path => files.Images.Read(path).Map(frame => (path, frame)))
           from luts in Needs.Luts.MapM(path => files.Luts.Read(path).Map(table => (path, table)))
           from kept in files.Images.Retain(Needs.Images)
           from held in files.Luts.Retain(Needs.Luts)
           let start = context with { Images = toHashMap(images), Luts = toHashMap(luts) }
           from graph in IO.lift(Effects.Filter(static effect => effect.Runs)
               .FoldM(new EffectGraph(start, [], input, start), (graph, effect) => effect.Read(new EffectStepping(graph, context.Depth))).As())
           select graph;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file sealed record EffectStepping(EffectGraph Graph, Option<OutputDepth> Depth) : EffectReader<Fin<EffectGraph>> {
    public override Fin<EffectGraph> Read<T>(Effect<T> effect) {
        EffectContext context = Graph.Context with { Depth = Graph.Context.Formed ? Depth : None };
        return effect.State.Pass(Graph.Root, context).Map(found => found
            .Bind(pass => BlendingMode.Normal.Mixed(Graph.Root, pass, effect.Mixed, []).Map(mixed => new EffectStep(effect, Graph.Root, pass, mixed, effect.State.After(effect.Mixed, context))))
            .Map(step => Graph with { Steps = Graph.Steps.Add(step), Root = step.Mixed, Context = step.Context })
            .IfNone(Graph));
    }
}
