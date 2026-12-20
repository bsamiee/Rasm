using System.ComponentModel.DataAnnotations;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;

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
        => edits.FoldM((Effects: Effects.ToImmutableList(), Unread), Apply).As().Map(static stack => new EffectChain(toSeq(stack.Effects), stack.Unread));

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
            from assets in files.Read(Needs)
            select context with { Images = assets.Images, Luts = assets.Luts, SourceColor = Some(context.SourceColor.IfNone((input, context.Encoding))) })
            .Bind(start => IO.lift(EffectGraph.Stepped(new EffectGraph(start, [], input, start) { Chain = Effects }, Effects)));
}

public sealed record EffectStep(Effect Effect, PixelPass Input, EffectResult Result, PixelPass Mixed, EffectContext Context) {
    public Option<ColorTransform> Color
        => Effect.Plain && Result is EffectResult.Picture { Pass: PixelPass.Point point } && ReferenceEquals(point.Input, Input) && point.Transform.Statistics.IsEmpty
            ? Some(point.Exposed(Effect.Exposure) is PixelPass.Point exposed && !ReferenceEquals(exposed, point)
                ? ColorTransform.Of([point.Transform, exposed.Transform])
                : point.Transform)
            : None;
}

public sealed record EffectGraph(EffectContext Start, Seq<EffectStep> Steps, PixelPass Root, EffectContext Context) {
    public EffectStage Through { get; init; } = EffectStage.Display;

    internal Seq<Effect> Chain { get; init; }

    public Seq<(ColorTransform Color, float Mix)> Colors => Steps.Filter(IsWithin).Choose(static step => step.Color.Map(color => (Color: color, Mix: step.Effect.Mixed)));

    public Seq<Effect> Omitted => Steps.Filter(IsWithin).Filter(static step => step.Color.IsNone).Map(static step => step.Effect);

    public PixelPass Colored(PixelPass input) => Colors.Fold(input, static (held, step) => held.Graded(step.Color, step.Mix));

    public Fin<EffectGraph> Until(Guid effect) {
        Seq<Effect> all = All;
        return IndexOf(all, held => held.Id == effect).ToFin(Fault.Of(ImagingReason.Missing, effect)).Map(index => {
            Seq<Effect> kept = all.Take(index + 1).Strict();
            ImmutableHashSet<Guid> ids = [.. kept.Map(static item => item.Id)];
            return Prefix(Steps.TakeWhile(step => ids.Contains(step.Effect.Id)).Strict(), kept);
        });
    }

    public Fin<EffectGraph> AtStage(EffectStage stage) {
        Seq<Effect> kept = All.Filter(effect => effect.Kind.Stage == stage).Strict();
        return Steps.ForAll(step => step.Effect.Kind.Stage == stage)
            ? this with { Chain = kept }
            : Stepped(Prefix([], kept), kept);
    }

    public Fin<EffectGraph> Without(Guid effect) {
        Seq<Effect> all = All;
        return IndexOf(all, held => held.Id == effect).ToFin(Fault.Of(ImagingReason.Missing, effect)).Bind(index => {
            Seq<Effect> remaining = (all.Take(index) + all.Skip(index + 1)).Strict();
            return IndexOf(Steps, step => step.Effect.Id == effect).Match(
                Some: at => Stepped(Prefix(Steps.Take(at).Strict(), remaining), all.Skip(index + 1)),
                None: () => this with { Chain = remaining });
        });
    }

    internal static Fin<EffectGraph> Stepped(EffectGraph initial, Seq<Effect> effects)
        => effects.Filter(static effect => effect.Runs)
            .FoldM(initial, static (graph, effect) => effect.Stepped(graph.Root, graph.Context with { Depth = graph.Context.Formed ? graph.Start.Depth : None })
                .Map(found => found.Map(step => graph with { Steps = graph.Steps.Add(step), Root = step.Mixed, Context = step.Context }).IfNone(graph)))
            .As()
            .Map(static graph => graph with { Through = StageOf(graph.Context) });

    private Seq<Effect> All => Chain.IsEmpty ? Steps.Map(static step => step.Effect) : Chain;

    private bool IsWithin(EffectStep step) => step.Effect.Kind.Stage <= Through;

    private EffectGraph Prefix(Seq<EffectStep> steps, Seq<Effect> chain)
        => steps.Last.Match(
            Some: last => this with { Steps = steps, Root = last.Mixed, Context = last.Context, Through = StageOf(last.Context), Chain = chain },
            None: () => this with { Steps = [], Root = Steps.Head.Map(static step => step.Input).IfNone(Root), Context = Start, Through = StageOf(Start), Chain = chain });

    private static EffectStage StageOf(EffectContext context) => context.Formed ? EffectStage.Display : EffectStage.SceneLight;

    private static Option<int> IndexOf<T>(Seq<T> items, Func<T, bool> match)
        => items.Map(static (item, index) => (Item: item, Index: index)).Find(entry => match(entry.Item)).Map(static entry => entry.Index);
}

public sealed record EffectLut(int Size = 33, [property: Range(-24f, 16f)] float Low = -10f, [property: Range(1f, 40f)] float Span = 20f)
    : IDomains<EffectLut> {
    private static readonly Seq<LutFormat> s_formats =
        (from shaper in LutFormat.Curve(new float[6], LutFormat.s_unitDomain)
         from lattice in LutFormat.Lattice(2, new float[24], LutFormat.s_unitDomain)
         let baked = ColorTransform.Of([shaper, lattice])
         select toSeq(LutFormat.Items).Filter(format => format.Encode(baked, nameof(EffectLut), FileMetadata.Empty).IsSucc).Strict())
        .ThrowIfFail();

    public static Seq<DomainRule<EffectLut>> Domains { get; } = [
        DomainRule.Of(static (EffectLut lut) => lut.Size, static _ => Scale.Count.Within(2d, double.Floor(double.Cbrt(16_384d * 16_384d)))),
        DomainRule.Of(static (EffectLut lut) => lut.Gamut, static _ => Gamut.Known),
        DomainRule.Of(static (EffectLut lut) => lut.Transfer, static _ => Transfer.Known),
        DomainRule.Of(static (EffectLut lut) => lut.Format, static _ => s_formats),
    ];

    public Gamut Gamut { get; init; } = Gamut.StandardRgb;
    public Transfer Transfer { get; init; } = new Transfer.Linear();
    public LutFormat Format { get; init; } = LutFormat.Cube;

    public ColorEncoding Target => new(Gamut, Transfer);

    public LutSpace Space(Gamut working) => LutSpace.Of(working, LogCurve.Allocation(Low, Low + Span, float.Exp2(Low)));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed record EffectFiles(FileCache<PixelFrame> Images, FileCache<ColorTransform> Luts) {
    internal static FileRules Picture { get; } = new(FileChoice.Open) {
        Kinds = [("Image", toSeq(SixLabors.ImageSharp.Configuration.Default.ImageFormatsManager.ImageFormats
            .SelectMany(static format => format.FileExtensions).Append("exr").Distinct(StringComparer.OrdinalIgnoreCase)
            .Select(static extension => $".{extension}")).Strict())],
    };

    public Func<string, IO<string>> Resolve { get; init; } = static path => IO.pure(path);

    public static EffectFiles Create(int capacity = 16, Option<Func<string, IO<PixelFrame>>> image = default)
        => new(new FileCache<PixelFrame>(image.IfNone(static path => ImageFile.Read(path)), capacity), new FileCache<ColorTransform>(LutFormat.Read, capacity));

    public IO<Unit> Check(EffectNeeds needs) => Read(needs).Map(unit);

    internal IO<(HashMap<string, PixelFrame> Images, HashMap<string, ColorTransform> Luts)> Read(EffectNeeds needs)
        => from paths in (needs.Images + needs.Luts).Distinct().MapM(path => Resolve(path).Map(resolved => (path, resolved)))
           let resolved = toHashMap(paths)
           from images in Read(Images, needs.Images, resolved)
           from luts in Read(Luts, needs.Luts, resolved)
           select (images, luts);

    private static IO<HashMap<string, T>> Read<T>(FileCache<T> cache, Seq<string> paths, HashMap<string, string> resolved) where T : notnull {
        Seq<(string Stored, string Resolved)> entries = paths.Choose(path => resolved.Find(path).Map(target => (Stored: path, Resolved: target))).Strict();
        return from files in toSeq(entries.AsEnumerable().DistinctBy(static entry => entry.Resolved, StringComparer.Ordinal))
                   .MapM(entry => (cache.Read(entry.Resolved)
                       | @catch(static error => error.IsType<Fault<ImagingReason>>(), error => IO.fail<T>(Fault.Of(ImagingReason.Unreadable, entry, inner: error))))
                       .Map(value => (Path: entry.Resolved, Value: value)))
               from retained in cache.Retain(files.Map(static file => file.Path))
               let loaded = toHashMap(files)
               select toHashMap(entries.Choose(entry => loaded.Find(entry.Resolved).Map(value => (entry.Stored, value))));
    }
}
