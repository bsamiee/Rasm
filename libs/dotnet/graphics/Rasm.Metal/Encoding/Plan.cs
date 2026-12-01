using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;

namespace Rasm.Metal.Encoding;

// --- [MODELS] --------------------------------------------------------------------------

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial record Work {
    public sealed record Frame : Work;
    public sealed record Guide(GuideRole Role) : Work;
    public sealed record Data(ImageSource Source) : Work;
    public sealed record Cached(IMTLTexture Texture) : Work;
    public sealed record Program(PixelPass Source, Seq<Call> Steps) : Work;
    public sealed record Kernel(Call Call, Seq<PixelPass> Textures, Option<PixelExtent> Extent) : Work;
    public sealed record Filtered(PixelPass.Filtered Pass, Seq<PixelPass> Lights) : Work;
    public sealed record Measured(PixelPass Input, Measurement Measurement) : Work;
    public sealed record Convolved(PixelPass.Convolved Pass) : Work;
    public sealed record Spectrum(PixelPass.Generated Pass) : Work;
    public sealed record Sorted(PixelPass.Sorted Pass) : Work;
    public sealed record Palettized(PixelPass Input, QuantizationScheme.Palette Palette, Option<Call> Dither) : Work;
    public sealed record Glyphs(ProceduralField.Glyphs Field, PixelExtent Extent) : Work;
    public sealed record Denoised(PixelPass.Denoised Pass) : Work;
}

internal sealed record Node(UInt128 Digest, Work Work, Seq<UInt128> Inputs, int Readers, bool Constant);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Plan {

    // --- [PLAN]

    private sealed record Planned(HashMap<UInt128, Seq<UInt128>> Readers, HashMap<UInt128, Node> Kept, Seq<UInt128> Order);

    internal static Seq<Node> Of(PassGraph graph, PixelPass root, Func<UInt128, Option<IMTLTexture>> cached) {
        UInt128 top = graph.Digest(root);
        Planned planned = graph.Nodes.FoldBack(new Planned(HashMap((top, Seq<UInt128>())), [], []), (held, node) => Visited(graph, held, node, cached));
        return planned.Order.Map(digest => planned.Kept[digest]).Strict();
    }

    private static Planned Visited(PassGraph graph, Planned held, Node node, Func<UInt128, Option<IMTLTexture>> cached) =>
        held.Readers.Find(node.Digest).Map(readers =>
                (cached(node.Digest).Map(texture => Kept(held, new Node(node.Digest, new Work.Cached(texture), [], readers.Count, Constant: true)))
                 || Absorbing(graph, held, node, readers).Map(outer => Read(held with { Kept = held.Kept.SetItem(outer.Digest, outer) }, node.Inputs, outer.Digest)))
                .IfNone(() => Kept(held, node with { Readers = readers.Count })))
            .IfNone(held);

    private static Planned Kept(Planned held, Node node) => Read(held with { Kept = held.Kept.Add(node.Digest, node), Order = node.Digest.Cons(held.Order) }, node.Inputs, node.Digest);

    private static Planned Read(Planned held, Seq<UInt128> inputs, UInt128 reader) =>
        held with { Readers = inputs.Fold(held.Readers, (readers, input) => readers.AddOrUpdate(input, found => found.Exists(known => known == reader) ? found : found.Add(reader), Seq(reader))) };

    // --- [FUSION]

    private static Option<Node> Absorbing(PassGraph graph, Planned held, Node inner, Seq<UInt128> readers) =>
        (inner.Work, readers) is (Work.Program before, [var single])
        && held.Kept[single] is { Work: Work.Program after } outer
        && outer.Constant == inner.Constant
        && graph.Digest(after.Source) == inner.Digest
        && !after.Steps.Bind(Sources).Exists(source => graph.Digest(source) == inner.Digest)
            ? Some(outer with { Work = new Work.Program(before.Source, Joined(before.Steps, after.Steps)), Inputs = (inner.Inputs + outer.Inputs.Filter(input => input != inner.Digest)).Distinct() })
            : None;

    private static Seq<PixelPass> Sources(Call call) =>
        call.Terms.Bindings.Map(static binding => binding.Source.Switch<Option<PixelPass>>(
            pass: static held => held.Source,
            texels: static _ => None,
            lattice: static _ => None,
            curve: static _ => None)).Somes();

    private static Seq<Call> Joined(Seq<Call> inner, Seq<Call> outer) =>
        inner.Last == Calls.Premultiply && outer.Head == Calls.Unpremultiply ? inner.Take(inner.Count - 1) + outer.Tail : inner + outer;

    // --- [LOWERING]

    internal static bool Constant(Work work, Seq<bool> inputs) => work is not (Work.Frame or Work.Guide) && inputs.ForAll(identity);

    internal static PixelPass Resolved(PixelPass pass) =>
        pass.Switch<PixelPass>(
            frame: static frame => frame,
            guide: static guide => guide,
            image: static image => new PixelPass.Positional(new PixelPass.Data(image.Source), new PositionalOperation.Premultiply()),
            data: static data => data,
            point: static point => point.Transform.Steps.IsEmpty ? Resolved(point.Input) : point,
            positional: static positional =>
                positional.Operation is PositionalOperation.Unpremultiply && Resolved(positional.Input) is PixelPass.Positional { Operation: PositionalOperation.Premultiply } premultiplied
                    ? Resolved(premultiplied.Input)
                    : positional,
            filtered: static filtered => filtered,
            warped: static warped => warped,
            generated: static generated => generated,
            convolved: static convolved => convolved,
            composited: static composited => composited,
            measured: static measured => measured.Measurement is Measurement.Scope { Kind: Scope.Chromaticity { Signal.Transfer: not Transfer.Linear } chromaticity }
                ? new PixelPass.Measured(
                    new PixelPass.Point(measured.Input, chromaticity.Signal.Transfer.Decode), new Measurement.Scope(chromaticity with { Signal = chromaticity.Signal with { Transfer = new Transfer.Linear() } }))
                : measured,
            quantized: static quantized => quantized.Scheme is QuantizationScheme.Jpeg { Encoding: not Transfer.Linear } jpeg
                ? new PixelPass.Point(new PixelPass.Quantized(new PixelPass.Point(quantized.Input, jpeg.Encoding.Encode), jpeg with { Encoding = new Transfer.Linear() }), jpeg.Encoding.Decode)
                : quantized,
            sorted: static sorted => sorted.Order is SortOrder.Spans { Direction.Transposed: true } spans ? spans.Pass(sorted.Input) : sorted,
            denoised: static denoised => denoised,
            kernel: static kernel => kernel);

    private static Seq<Call> Straight(Seq<Call> steps) => Calls.Unpremultiply.Cons(steps).Add(Calls.Premultiply);

    private static PixelPass.Positional Unpremultiplied(PixelPass pass) => new PixelPass.Positional(pass, new PositionalOperation.Unpremultiply());

    private static Measurement Compared(Measurement measurement) => measurement is Measurement.Comparison comparison ? new Measurement.Comparison(Unpremultiplied(comparison.Reference)) : measurement;

    internal static Work Lowering(PixelPass pass) =>
        pass.Switch(
            frame: static _ => new Work.Frame(),
            guide: static guide => new Work.Guide(guide.Role),
            image: static image => Lowering(Resolved(image)),
            data: static data => new Work.Data(data.Source),
            point: static point => new Work.Program(point.Input, Straight(point.Transform.Steps.Bind(step => Calls.Color(step, point.Input)))),
            positional: static positional => new Work.Program(positional.Input, [Calls.Positional(positional.Operation)]),
            filtered: static filtered => new Work.Filtered(filtered, Calls.Lights(filtered.Filter)),
            warped: static warped => new Work.Kernel(Calls.Warped(warped), [warped.Input], None),
            generated: static generated => Calls.Generated(generated.Field).Match<Work>(
                Some: call => new Work.Kernel(call, [], Some(generated.Extent)),
                None: () => generated.Field is ProceduralField.Glyphs glyphs ? new Work.Glyphs(glyphs, generated.Extent) : new Work.Spectrum(generated)),
            convolved: static convolved => new Work.Convolved(convolved),
            composited: static composited => new Work.Kernel(Calls.Composited(composited), [composited.Backdrop, composited.Layer], None),
            measured: static measured => new Work.Measured(Unpremultiplied(measured.Input), Compared(measured.Measurement)),
            quantized: static quantized => quantized.Scheme.Switch(quantized,
                uniform: static (owner, uniform) => uniform.Method.Pattern.Match<Work>(
                    Left: _ => new Work.Program(owner.Input, Straight([Calls.Uniform(uniform)])),
                    Right: _ => new Work.Kernel(Calls.Uniform(uniform), [owner.Input], None)),
                posterized: static (owner, posterized) => new Work.Program(owner.Input, Straight([Calls.Posterized(posterized)])),
                palette: static (owner, palette) => new Work.Palettized(owner.Input, palette, Calls.Palette(palette)),
                jpeg: static (owner, jpeg) => new Work.Kernel(Calls.Jpeg(jpeg), [owner.Input], None)),
            sorted: static sorted => new Work.Sorted(sorted),
            denoised: static denoised => new Work.Denoised(denoised),
            kernel: static kernel => new Work.Kernel(Calls.Kernel(kernel.Function), kernel.Arguments, Some(kernel.Extent)));
}
