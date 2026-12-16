using System.ComponentModel.DataAnnotations;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;
using Rasm.UI.Editing.Properties;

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
    internal EffectChain(Seq<Effect> effects, Seq<StoredEffect> unread)
        => (Effects, Unread, Needs) = (toSeq(effects.OrderBy(static effect => effect.Kind.Stage)).Strict(), unread, effects.Filter(static effect => effect.Runs).Fold(EffectNeeds.None, static (needs, effect) => needs + effect.Needs));

    public static EffectChain Empty { get; } = new([], []);

    public Seq<Effect> Effects { get; }
    public Seq<StoredEffect> Unread { get; }
    public EffectNeeds Needs { get; }

    // --- [EDITS]

    [MethodShape]
    public static Fin<EffectChain> Validated(Seq<Effect> effects, Seq<StoredEffect> unread = default)
        => effects.Traverse(static effect => effect.Supported).As().Bind(supported =>
            toSeq((supported.Map(static effect => effect.Id) + unread.Map(static stored => stored.Id)).CountBy(static id => id).Where(static held => held.Value > 1)) switch {
                [] => Fin.Succ(new EffectChain(supported, unread)),
                [var repeated, ..] => Fault.Of(ImagingReason.Repeated, repeated.Key),
            });

    public Option<Effect> Find(Guid effect) => Effects.Find(held => held.Id == effect);

    public Fin<EffectChain> Applied(params Seq<EffectEdit> edits)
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
            EffectEdit.Replace { Effect: var effect } => stack.Effects.TakeWhile(held => held.Id != effect.Id).Count switch {
                var index when index < stack.Effects.Count => Validated(stack.Effects.Take(index).Add(effect) + stack.Effects.Skip(index + 1), stack.Unread),
                _ => Fault.Of(ImagingReason.Missing, effect.Id),
            },
        }).As();

    // --- [GRAPH]

    public IO<EffectGraph> Graph(PixelPass input, EffectContext context, EffectFiles files)
        => from unread in Unread.Find(static stored => stored.On && stored.Mix is not 0f).Traverse(static stored => IO.fail<Unit>(stored.Reason)).As()
           from images in Needs.Images.MapM(path => files.Read(files.Images, path))
           from luts in Needs.Luts.MapM(path => files.Read(files.Luts, path))
           from kept in files.Images.Retain(images.Map(static read => read.Resolved))
           from retained in files.Luts.Retain(luts.Map(static read => read.Resolved))
           let start = context with { Images = toHashMap(images.Map(static read => (read.Stored, read.Value))), Luts = toHashMap(luts.Map(static read => (read.Stored, read.Value))) }
           from graph in IO.lift(Effects.Filter(static effect => effect.Runs).FoldM(new EffectGraph(start, [], input, start), (graph, effect) =>
               effect.Stepped(graph.Root, graph.Context with { Depth = graph.Context.Formed ? context.Depth : None })
                   .Map(found => found.Map(step => graph with { Steps = graph.Steps.Add(step), Root = step.Mixed, Context = step.Context }).IfNone(graph))).As())
           select graph with { Through = graph.Context.Formed ? EffectStage.Display : EffectStage.SceneLight };
}

public sealed record EffectStep(Effect Effect, PixelPass Input, EffectResult Result, PixelPass Mixed, EffectContext Context) {
    public Option<ColorTransform> Color
        => Effect.Plain && Result is EffectResult.Picture { Pass: PixelPass.Point point } && ReferenceEquals(point.Input, Input) && point.Transform.Statistics.IsEmpty ? Some(point.Transform) : None;
}

public sealed record EffectGraph(EffectContext Start, Seq<EffectStep> Steps, PixelPass Root, EffectContext Context) {
    public EffectStage Through { get; init; } = EffectStage.Display;

    public Seq<(ColorTransform Color, float Mix)> Colors => Steps.Filter(IsWithin).Choose(static step => step.Color.Map(color => (Color: color, Mix: step.Effect.Mixed)));

    public Seq<Effect> Omitted => Steps.Filter(IsWithin).Filter(static step => step.Color.IsNone).Map(static step => step.Effect);

    private bool IsWithin(EffectStep step) => step.Effect.Kind.Stage <= Through;

    public PixelPass Colored(PixelPass input) => Colors.Fold(input, static (held, step) => held.Graded(step.Color, step.Mix));
}

public sealed record EffectLut([property: Range(2, 256)] int Size = 33, [property: Range(-24f, 16f)] float Low = -10f, [property: Range(1f, 40f)] float Span = 20f)
    : IDomains<EffectLut> {
    private static readonly Seq<LutFormat> s_formats =
        (from shaper in LutFormat.Curve(new float[6], LutFormat.s_unitDomain)
         from lattice in LutFormat.Lattice(2, new float[24], LutFormat.s_unitDomain)
         let baked = ColorTransform.Of([shaper, lattice])
         let described = new FileMetadata(None, None, None, Map<string, string>())
         select toSeq(LutFormat.Items).Filter(format => format.Encode(baked, nameof(EffectLut), described).IsSucc).Strict())
        .ThrowIfFail();

    public static Seq<DomainRule<EffectLut>> Domains { get; } = [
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
    public Func<string, IO<string>> Resolve { get; init; } = static path => IO.pure(path);

    public static EffectFiles Create(int capacity = 16, Option<Func<string, IO<PixelFrame>>> image = default)
        => new(new FileCache<PixelFrame>(image.IfNone(static path => ImageFile.Read(path)), capacity), new FileCache<ColorTransform>(LutFormat.Read, capacity));

    internal IO<(string Stored, string Resolved, T Value)> Read<T>(FileCache<T> cache, string stored) where T : notnull
        => from resolved in Resolve(stored)
           from value in cache.Read(resolved)
               | @catch(static error => error.IsType<Fault<ImagingReason>>(), error => IO.fail<T>(Fault.Of(ImagingReason.Unreadable, (stored, resolved), inner: error)))
           select (stored, resolved, value);
}
