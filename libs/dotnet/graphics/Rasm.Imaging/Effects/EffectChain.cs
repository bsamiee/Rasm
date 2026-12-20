using System.Collections.Generic;
using System.Text.Json;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StoredEffect(Guid Id, int At, bool On, float Mix, JsonElement Entry, Error Reason);

public closed record EffectEdit {
    public sealed record Insert(Effect Effect, Option<int> At = default) : EffectEdit;
    public sealed record Remove(Guid Effect) : EffectEdit;
    public sealed record Move(Guid Effect, int To) : EffectEdit;
    public sealed record Replace(Effect Effect) : EffectEdit;
}

public sealed record EffectChain {
    internal EffectChain(Seq<Effect> effects, Seq<StoredEffect> unread) {
        Effects = toSeq(effects.OrderBy(static effect => effect.Kind.Stage)).Strict();
        Unread = toSeq(unread.OrderBy(static stored => stored.At)).Strict();
        Needs = Effects.Fold(EffectNeeds.None, static (needs, effect) => needs + effect.Needs);
    }

    public static EffectChain Empty { get; } = new([], []);

    public Seq<Effect> Effects { get; }
    public Seq<StoredEffect> Unread { get; }
    public EffectNeeds Needs { get; }

    // --- [EDITS]

    [MethodShape]
    public static Fin<EffectChain> Validated(Seq<Effect> effects, Seq<StoredEffect> unread = default)
        => from supported in effects.Traverse(static effect => effect.Supported).As()
           let ids = supported.Map(static effect => effect.Id) + unread.Map(static stored => stored.Id)
           from valid in Fault.Unless(!ids.Exists(static id => id == Guid.Empty), ImagingReason.Missing, Guid.Empty)
           from unique in toSeq(ids.CountBy(static id => id)).Find(static count => count.Value > 1)
               .Traverse(static repeated => Fin.Fail<Unit>(Fault.Of(ImagingReason.Repeated, repeated.Key))).As()
           select new EffectChain(supported, unread);

    public Option<Effect> Find(Guid effect) => Effects.Find(held => held.Id == effect);

    public EffectChain Through(EffectStage stage) => new(Effects.TakeWhile(effect => effect.Kind.Stage <= stage).Strict(), Unread);

    public Fin<EffectChain> Through(Guid effect)
        => Effects.Map((entry, index) => (entry.Id, Count: index + 1)).Find(entry => entry.Id == effect)
            .ToFin(Fault.Of(ImagingReason.Missing, effect)).Map(end => new EffectChain(Effects.Take(end.Count).Strict(),
                Unread.Map((entry, index) => (Entry: entry, Before: entry.At - index))
                    .TakeWhile(held => held.Before < end.Count).Map(static held => held.Entry).Strict()));

    public Fin<EffectChain> Applied(params Seq<EffectEdit> edits)
        => Apply(edits).Map(static stack => new EffectChain(toSeq(stack.Effects), stack.Unread));

    public Fin<EffectChain> Edited(Func<Effect, bool> selected, Seq<Effect> replacement) {
        Seq<Effect> before = Effects.Filter(selected).Strict();
        Seq<Effect> requested = replacement.Strict();
        HashMap<Guid, Effect> next = toHashMap(requested.Map(static effect => (effect.Id, effect)));
        FrozenSet<Guid> existing = before.Map(static effect => effect.Id).ToFrozenSet();
        return before.SequenceEqual(requested) ? this :
               from unique in Fault.Unless(requested.Count == next.Count, ImagingReason.Repeated, nameof(Effect.Id))
               let changes = before.Bind(effect => next.Find(effect.Id).Match<Seq<EffectEdit>>(
                   Some: changed => effect == changed ? [] : [new EffectEdit.Replace(changed)],
                   None: () => [new EffectEdit.Remove(effect.Id)]))
               let inserts = requested.Filter(effect => !existing.Contains(effect.Id)).Map<EffectEdit>(static effect => new EffectEdit.Insert(effect))
               from applied in Apply(changes + inserts)
               from ordered in Ordered(applied.Effects, applied.Unread, next, requested)
               select ordered;
    }

    public Fin<(EffectEdit.Insert Edit, EffectChain Stack)> TryInsert(Effect effect, IEnumerable<Guid> candidates) {
        FrozenSet<Guid> occupied = (Effects.Map(static held => held.Id) + Unread.Map(static held => held.Id)).ToFrozenSet();
        return from id in toSeq(candidates).Find(candidate => candidate != Guid.Empty && !occupied.Contains(candidate))
                   .ToFin(Fault.Of(ImagingReason.Repeated, effect.Kind.Id))
               let edit = new EffectEdit.Insert(effect with { Id = id })
               from applied in Applied(edit)
               select (edit, applied);
    }

    private Fin<(ImmutableList<Effect> Effects, Seq<StoredEffect> Unread)> Apply(Seq<EffectEdit> edits)
        => edits.FoldM((Effects: Effects.ToImmutableList(), Unread), Apply).As();

    private static Fin<EffectChain> Ordered(ImmutableList<Effect> effects, Seq<StoredEffect> unread, HashMap<Guid, Effect> next, Seq<Effect> replacement) {
        Seq<Guid> selected = toSeq(effects).Map(static effect => effect.Id).Filter(next.ContainsKey).Strict();
        return selected.SequenceEqual(replacement.Map(static effect => effect.Id)) ? new EffectChain(toSeq(effects), unread) : Reordered();

        Fin<EffectChain> Reordered() {
            Dictionary<Guid, Effect> slots = selected.AsEnumerable().Zip(replacement, static (id, effect) => (Id: id, Effect: effect))
                .ToDictionary(static pair => pair.Id, static pair => pair.Effect);
            Effect[] ordered = [.. effects.Select(effect => slots.GetValueOrDefault(effect.Id, effect))];
            return Fault.Unless(ordered.Zip(ordered.Skip(1)).All(static pair => pair.First.Kind.Stage <= pair.Second.Kind.Stage),
                ImagingReason.StageBorder, replacement.Map(static effect => effect.Kind.Stage))
                .Map(_ => new EffectChain(toSeq(ordered), unread.IsEmpty ? unread : MovedUnread(effects, ordered, unread)));
        }
    }

    private static Seq<StoredEffect> MovedUnread(ImmutableList<Effect> effects, Effect[] ordered, Seq<StoredEffect> unread) {
        Dictionary<Guid, int> positions = ordered.Index().ToDictionary(static row => row.Item.Id, static row => row.Index + 1);
        int[] cuts = [.. toSeq(effects).Scan(0, (end, effect) => int.Max(end, positions[effect.Id]))];
        return unread.Map((stored, index) => (stored.At - (long)index) switch {
            >= 0 and var at when at <= effects.Count => stored with { At = cuts[(int)at] + index },
            _ => stored,
        });
    }

    private static Fin<(ImmutableList<Effect> Effects, Seq<StoredEffect> Unread)> Apply(
        (ImmutableList<Effect> Effects, Seq<StoredEffect> Unread) stack, EffectEdit edit) {
        (ImmutableList<Effect> effects, Seq<StoredEffect> unread) = stack;
        return edit switch {
            EffectEdit.Insert { Effect: var effect, At: var at } =>
                from index in Fault.Unless(at.ForAll(target => target >= 0 && target <= effects.Count), ImagingReason.Range, at.IfNone(effects.Count))
                from supported in effect.Supported
                from valid in Fault.Unless(effect.Id != Guid.Empty, ImagingReason.Missing, effect.Id)
                from unique in Fault.Unless(!effects.Exists(held => held.Id == effect.Id) && !unread.Exists(held => held.Id == effect.Id), ImagingReason.Repeated, effect.Id)
                let first = effects.FindLastIndex(held => held.Kind.Stage < effect.Kind.Stage) + 1
                let last = effects.FindLastIndex(held => held.Kind.Stage <= effect.Kind.Stage) + 1
                let position = int.Clamp(at.IfNone(last), first, last)
                select (effects.Insert(position, supported), Shifted(unread, effects.Count, position)),
            EffectEdit.Remove { Effect: var id } when effects.FindIndex(held => held.Id == id) is >= 0 and var position =>
                (effects.RemoveAt(position), Shifted(unread, position, effects.Count)),
            EffectEdit.Remove { Effect: var id } =>
                from removed in unread.Find(held => held.Id == id).ToFin(Fault.Of(ImagingReason.Missing, id))
                select (effects, unread.Filter(held => held.Id != id).Map(held => held.At > removed.At ? held with { At = held.At - 1 } : held).Strict()),
            EffectEdit.Move { Effect: var id, To: var to } =>
                from position in Position(effects, id)
                let moving = effects[position]
                let rest = effects.RemoveAt(position)
                from inside in Fault.Unless(to >= 0 && to <= rest.Count, ImagingReason.Range, to)
                from stage in Fault.Unless((to is 0 || rest[to - 1].Kind.Stage <= moving.Kind.Stage) && (to == rest.Count || rest[to].Kind.Stage >= moving.Kind.Stage),
                    ImagingReason.StageBorder, moving.Kind.Stage)
                select (rest.Insert(to, moving), Shifted(unread, position, to)),
            EffectEdit.Replace { Effect: var effect } =>
                from position in Position(effects, effect.Id)
                from supported in effect.Supported
                let replaced = effects.SetItem(position, supported)
                select effects[position].Kind.Stage == supported.Kind.Stage ? (replaced, unread) : Replaced(replaced, unread, position, effect.Id),
        };
    }

    private static (ImmutableList<Effect>, Seq<StoredEffect>) Replaced(ImmutableList<Effect> effects, Seq<StoredEffect> unread, int before, Guid effect) {
        ImmutableList<Effect> ordered = [.. effects.OrderBy(static held => held.Kind.Stage)];
        return (ordered, Shifted(unread, before, ordered.FindIndex(held => held.Id == effect)));
    }

    private static Fin<int> Position(ImmutableList<Effect> effects, Guid id)
        => Some(effects.FindIndex(held => held.Id == id)).Filter(static index => index >= 0).ToFin(Fault.Of(ImagingReason.Missing, id));

    private static Seq<StoredEffect> Shifted(Seq<StoredEffect> unread, int from, int to)
        => unread.Map(static (held, place) => (Held: held, Before: held.At - place))
            .Map(row => (row.Before > from, row.Before > to) switch {
                (true, false) => row.Held with { At = row.Held.At - 1 },
                (false, true) => row.Held with { At = row.Held.At + 1 },
                (true, true) or (false, false) => row.Held,
            })
            .Strict();

    // --- [GRAPH]

    public IO<EffectGraph> Graph(PixelPass input, EffectContext context, EffectFiles files)
        => (from unread in Unread.Find(static stored => stored.On && stored.Mix is not 0f).Traverse(static stored => IO.fail<Unit>(stored.Reason)).As()
            from assets in files.Read(Needs with {
                Images = Needs.Images.Filter(path => !context.Images.ContainsKey(path)),
                Luts = Needs.Luts.Filter(path => !context.Luts.ContainsKey(path)),
            })
            select context with {
                Images = context.Images.Union(assets.Images),
                Luts = context.Luts.Union(assets.Luts),
                SourceColor = Some(context.SourceColor.IfNone((input, context.Encoding))),
            })
            .Bind(start => IO.lift(EffectGraph.Stepped(new EffectGraph(start, [], input, start) { Chain = Effects }, Effects)));
}
