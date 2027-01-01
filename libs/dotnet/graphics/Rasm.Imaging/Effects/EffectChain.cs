using System.Collections.Generic;
using System.IO.Hashing;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StoredEffect(Guid Id, int At, bool Runs, JsonElement Entry, Error Reason);

public closed record EffectEdit {
    public sealed record Insert(Effect Effect, Option<int> At = default) : EffectEdit;
    public sealed record Remove(Guid Effect) : EffectEdit;
    public sealed record Move(Guid Effect, int To) : EffectEdit;
    public sealed record Replace(Effect Effect) : EffectEdit;
}

[JsonConverter(typeof(StandardChainJson))]
public sealed record EffectChain {
    private static readonly ConditionalWeakTable<EffectChain, StrongBox<JsonElement>> s_encoded = [];

    public static EffectChain Empty { get; } = new([], []);

    public Seq<Effect> Effects { get; }
    public Seq<StoredEffect> Unread { get; }
    public EffectNeeds Needs { get; }

    internal EffectChain(Seq<Effect> effects, Seq<StoredEffect> unread) {
        Effects = toSeq(effects.OrderBy(static effect => effect.Kind.Stage)).Strict();
        Unread = toSeq(unread.OrderBy(static stored => stored.At)).Strict();
        Needs = Effects.Fold(EffectNeeds.None, static (needs, effect) => needs + effect.Needs);
    }

    public Fin<Unit> Readable => Unread.Find(static stored => stored.Runs).Match<Fin<Unit>>(Some: static stored => stored.Reason, None: static () => unit);

    // --- [READINGS]

    [MethodShape]
    public static Fin<EffectChain> Validated(Seq<Effect> effects, Seq<StoredEffect> unread = default)
        => from supported in effects.Traverse(static effect => effect.Supported).As()
           let ids = supported.Map(static effect => effect.Id) + unread.Map(static stored => stored.Id)
           from valid in Fault.Unless(!ids.Exists(static id => id == Guid.Empty), ImagingReason.Missing, Guid.Empty)
           from unique in toSeq(ids.CountBy(static id => id)).Find(static count => count.Value > 1)
               .Traverse(static repeated => Fin.Fail<Unit>(Fault.Of(ImagingReason.Repeated, repeated.Key))).As()
           select new EffectChain(supported, unread);

    public Seq<SceneSight> Sights(EffectContext context) => Effects.Bind(effect => effect.Sights(context)).Distinct().Strict();

    public Option<Effect> Find(Guid effect) => Effects.Find(held => held.Id == effect);

    public bool Equivalent(EffectChain other) => this == other || JsonElement.DeepEquals(Encoded, other.Encoded);

    private JsonElement Encoded => s_encoded.GetOrAdd(this, static chain => new(JsonSerializer.SerializeToElement(chain, EffectCatalog.Standard.Info))).Value;

    public EffectChain Through(EffectStage stage) => new(Effects.TakeWhile(effect => effect.Kind.Stage <= stage).Strict(), Unread);

    public Fin<EffectChain> Through(Guid effect)
        => Position(Effects, effect).Map(end => new EffectChain(Effects.Take(end + 1), Unread.TakeWhile((entry, index) => entry.At - index <= end)));

    public EffectChain Supplied(Seq<PlaneRole> guides) {
        FrozenSet<PlaneRole> held = guides.ToFrozenSet();
        return Needs.Guides.ForAll(held.Contains) ? this
            : new(Effects.Map(effect => effect.Needs.Guides.ForAll(held.Contains) ? effect : effect with { On = false }), Unread);
    }

    public IO<EffectGraph> Graph(Picture input, EffectContext context, EffectFiles files)
        => (from readable in IO.lift(Readable)
            from assets in files.Read(Needs with {
                Images = Needs.Images.Filter(path => !context.Images.ContainsKey(path)),
                Luts = Needs.Luts.Filter(path => !context.Luts.ContainsKey(path)),
                Clips = Needs.Clips.Filter(path => !context.Clips.ContainsKey(path)),
            })
            select context with {
                Images = context.Images.Union(assets.Images),
                Luts = context.Luts.Union(assets.Luts),
                Clips = context.Clips.Union(assets.Clips),
                SourceColor = Some(context.SourceColor.IfNone((input, context.Encoding))),
                Shot = Some(context.Shot.IfNone(() => new Shot(Clip.PicturesPerSecond, static _ => UInt128.Zero, (_, _) => (input, context)) { Unstated = true })),
            })
            .Bind(start => IO.lift(EffectGraph.Stepped(new EffectGraph(start, [], input, start) { Chain = Effects }, Effects)));

    public IO<EffectChain> Settled(IRenderer renderer, Func<EffectChain, IO<PixelReader>> drawn)
        => Effects.FoldM(this, (chain, effect) => effect.Measuring().Match(
            Some: measuring => from picture in drawn(new EffectChain(chain.Effects.TakeWhile(held => held.Id != effect.Id).Strict(), []))
                               from stated in measuring(picture, renderer)
                               from settled in IO.lift(chain.Applied(new EffectEdit.Replace(stated)))
                               select settled,
            None: () => IO.pure(chain)));

    public Differences<EffectChain> Differences(EffectChain to) {
        HashMap<Guid, Effect> originals = toHashMap(Effects.Map(static effect => (effect.Id, Effect: effect)) + toSeq(
            from added in Unmatched(to, this)
            join removed in Unmatched(this, to) on (added.Effect.Kind, added.Index) equals (removed.Effect.Kind, removed.Index)
            select (added.Effect.Id, removed.Effect)));
        Seq<EffectPair> pairs = to.Effects.Choose(after => originals.Find(after.Id).Map(before => new EffectPair(this, to, before, after))).Strict();
        HashMap<Guid, EffectPair> matched = toHashMap(pairs.Bind(static pair => Seq((pair.Before.Id, pair), (pair.After.Id, pair))));
        Seq<EffectPair> ordered = Effects.Choose(effect => matched.Find(effect.Id)).Strict();
        return new([
            .. ordered == pairs ? [] : Seq<Difference<EffectChain>>(new EffectOrder(ordered, pairs)),
            .. to.Effects.Map((after, at) => matched.Find(after.Id).Match(
                Some: static pair => pair.Differences(), None: () => Seq(Placed(to, after, at, adds: true)))).Flatten(),
            .. Effects.Choose((at, before) => matched.ContainsKey(before.Id) ? None : Some(Placed(this, before, at, adds: false))),
        ]);

        static IEnumerable<(int Index, Effect Effect)> Unmatched(EffectChain source, EffectChain other)
            => source.Effects.ExceptBy(other.Effects.Map(static effect => effect.Id), static effect => effect.Id).IndexBy(static effect => effect.Kind);

        Difference<EffectChain> Placed(EffectChain source, Effect effect, int at, bool adds)
            => new EffectPresence(effect, adds, chain => source.Effects.Take(at).Rev().Choose(prior => Neighbor(chain, prior)).Head.Map(static index => index + 1)
                || source.Effects.Skip(at + 1).Choose(next => Neighbor(chain, next)).Head) { Divides = effect.Kind.Mixes && effect.Mix.Value is not 0f };

        Option<int> Neighbor(EffectChain chain, Effect neighbor)
            => (matched.Find(neighbor.Id).Bind(pair => pair.In(chain)) || chain.Find(neighbor.Id)).Map(held => chain.Effects.FindIndex(effect => effect.Id == held.Id));
    }

    // --- [EDITS]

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

    public Fin<(EffectEdit.Insert Edit, EffectChain Stack)> TryInsert(Effect effect)
        => TryInsert(effect, Enumerable.InfiniteSequence(0, 1).Select(at => at is 0 ? effect.Id : new Guid(XxHash128.Hash(effect.Id.ToByteArray(), at), bigEndian: true)));

    public Fin<(EffectEdit.Insert Edit, EffectChain Stack)> TryInsert(Effect effect, IEnumerable<Guid> candidates) {
        FrozenSet<Guid> occupied = (Effects.Map(static held => held.Id) + Unread.Map(static held => held.Id)).ToFrozenSet();
        return from id in toSeq(candidates).Find(candidate => candidate != Guid.Empty && !occupied.Contains(candidate))
                   .ToFin(Fault.Of(ImagingReason.Repeated, effect.Kind.Key))
               let edit = new EffectEdit.Insert(effect with { Id = id })
               from applied in Applied(edit)
               select (edit, applied);
    }

    public static Property<EffectChain, T> Setting<T>(Property<Effect, T> setting, Effect first, Func<Effect, bool> matches) where T : notnull
        => setting.Under<EffectChain>(
            chain => chain.Effects.Find(matches) || Some(first),
            (chain, next) => chain.Effects.Find(matches).Match(
                Some: held => chain.Applied(new EffectEdit.Replace(next with { Id = held.Id })),
                None: () => chain.TryInsert(next).Map(static inserted => inserted.Stack)));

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

    internal static Fin<int> Position(IEnumerable<Effect> effects, Guid id)
        => Some(effects.FindIndex(held => held.Id == id)).Filter(static index => index >= 0).ToFin(Fault.Of(ImagingReason.Missing, id));

    private static Seq<StoredEffect> Shifted(Seq<StoredEffect> unread, int from, int to)
        => unread.Map(static (held, place) => (Held: held, Before: held.At - place))
            .Map(row => (row.Before > from, row.Before > to) switch {
                (true, false) => row.Held with { At = row.Held.At - 1 },
                (false, true) => row.Held with { At = row.Held.At + 1 },
                (true, true) or (false, false) => row.Held,
            })
            .Strict();
}

file sealed record EffectPair(EffectChain From, EffectChain To, Effect Before, Effect After) {
    internal Key Key => new Key.Named(Before.Id.ToString("D"));

    internal Option<Effect> In(EffectChain chain)
        => chain.Find(Before.Id) || chain.Find(After.Id)
            || chain.Effects.Filter(held => held.Kind == Before.Kind && From.Find(held.Id).IsNone && To.Find(held.Id).IsNone)
                .At(From.Effects.TakeWhile(held => held.Id != Before.Id).Filter(held => held.Kind == Before.Kind && chain.Find(held.Id).IsNone).Count);

    internal Seq<Difference<EffectChain>> Differences() {
        Property<EffectChain, Effect> placed = new(Key, After.Kind.Name, In) {
            Write = Some<Func<EffectChain, Effect, Fin<EffectChain>>>(static (chain, effect) => chain.Applied(new EffectEdit.Replace(effect))),
        };
        return (Before.Kind == After.Kind ? [] : Seq<Difference<EffectChain>>(new EffectSubstitution(this)))
            + After.Compared(Before).Bind(setting => setting.Under(placed).Differences(From, To));
    }
}

file sealed record EffectSubstitution(EffectPair Pair) : Difference<EffectChain>(Pair.Key, [nameof(Effect)]) {
    public override (Option<string> From, Option<string> To) Values(QuantityFormat format) => (Pair.Before.Kind.Name, Pair.After.Kind.Name);

    public override Option<double> Share(EffectChain state) => Pair.In(state).Map(held => held.Kind == Pair.After.Kind ? 1d : 0d);

    protected override Func<EffectChain, Fin<EffectChain>> Moved(EffectChain state, double by) {
        Effect next = by > 0d ? Pair.After : Pair.Before;
        return chain => Pair.In(chain).Filter(held => held.Kind != next.Kind).Match(
            Some: held => chain.Applied(new EffectEdit.Replace(next with {
                Id = held.Id,
                On = held.On,
                Mix = held.Mix,
                Exposure = held.Exposure,
                Blend = held.Blend,
                Logarithmic = held.Logarithmic,
                Where = held.Where,
                Motions = held.Motions,
            })),
            None: () => chain);
    }
}

file sealed record EffectOrder(Seq<EffectPair> Before, Seq<EffectPair> After) : Difference<EffectChain>(new Key.Named("Order"), ["Order"]) {
    public override (Option<string> From, Option<string> To) Values(QuantityFormat format) {
        return (Listed(Before), Listed(After));

        string Listed(Seq<EffectPair> pairs) => format.Listed(pairs.Map(static pair => pair.After.Kind.Name));
    }

    public override Option<double> Share(EffectChain state)
        => Some(After.Choose(pair => pair.In(state)).Map(static held => held.Id).Strict()).Filter(static held => held.Count > 1)
            .Map(wanted => state.Effects.Map(static held => held.Id).Filter(wanted.ToFrozenSet().Contains) == wanted ? 1d : 0d);

    protected override Func<EffectChain, Fin<EffectChain>> Moved(EffectChain state, double by) {
        Seq<Guid> wanted = (by > 0d ? After : Before).Choose(pair => pair.In(state)).Map(static held => held.Id).Strict();
        FrozenSet<Guid> selected = wanted.ToFrozenSet();
        return chain => chain.Edited(effect => selected.Contains(effect.Id), wanted.Choose(chain.Find));
    }
}

file sealed record EffectPresence(Effect Placed, bool Adds, Func<EffectChain, Option<int>> Position)
    : Difference<EffectChain>(new Key.Named(Placed.Id.ToString("D")), [Placed.Kind.Name]) {
    public override (Option<string> From, Option<string> To) Values(QuantityFormat format) {
        Option<string> mix = format.Write(Scale.Percent.Notation, Placed.Mix.Value);
        return Adds ? (None, mix) : (mix, None);
    }

    public override Option<double> Share(EffectChain state) => Adds ? Present(state) : 1d - Present(state);

    protected override Func<EffectChain, Fin<EffectChain>> Moved(EffectChain state, double by) {
        double present = double.Round(Present(state) + (Adds ? by : -by), 6, MidpointRounding.ToEven);
        bool kept = Adds && Divides && state.Find(Placed.Id).Exists(held => (held with { Mix = held.Mix.Map(_ => Placed.Mix.Value) }) != Placed);
        float mix = Divides ? float.Clamp((float)(Placed.Mix.Value * present), 0f, 1f) : Placed.Mix.Value;
        return chain => (chain.Find(Placed.Id), present > 0d || kept) switch {
            ( { IsSome: true } held, true) => Divides ? held.Filter(effect => effect.Mix.Value != mix).Match(
                Some: effect => chain.Applied(new EffectEdit.Replace(effect with { Mix = effect.Mix.Map(_ => mix) })), None: () => chain) : chain,
            ( { IsSome: true }, false) => chain.Applied(new EffectEdit.Remove(Placed.Id)),
            (_, true) => chain.Applied(new EffectEdit.Insert(Placed with { Mix = Placed.Mix.Map(_ => mix) }, Position(chain))),
            (_, false) => chain,
        };
    }

    private double Present(EffectChain chain) => chain.Find(Placed.Id).Map(held => Divides ? (double)held.Mix.Value / Placed.Mix.Value : 1d).IfNone(0d);
}
