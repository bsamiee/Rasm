using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Metal.Encoding;

// --- [MODELS] --------------------------------------------------------------------------

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Work {
    public sealed record Frame : Work;
    public sealed record Guide(GuideRole Role) : Work;
    public sealed record Data(ImageSource Source) : Work;
    public sealed record Cached(IMTLTexture Texture) : Work;
    public sealed record Program(PixelPass Source, Seq<Call> Steps) : Work;
    public sealed record Library(Call Kernel, Seq<PixelPass> Textures, Option<PixelExtent> Extent) : Work;
    public sealed record Product(PixelPass.Kernel Pass) : Work;
    public sealed record Filtered(PixelPass.Filtered Pass) : Work;
    public sealed record Measured(PixelPass.Measured Pass) : Work;
    public sealed record Convolved(PixelPass.Convolved Pass) : Work;
    public sealed record Spectrum(PixelPass.Generated Pass) : Work;
    public sealed record Sorted(PixelPass.Sorted Pass) : Work;
    public sealed record Palettized(PixelPass Input, QuantizationScheme.Palette Palette) : Work;
    public sealed record Glyphs(ProceduralField.Glyphs Field, PixelExtent Extent) : Work;
    public sealed record Denoised(PixelPass.Denoised Pass) : Work;
}

public sealed record Node(UInt128 Digest, Work Work, Seq<int> Inputs, int Readers, bool Constant);

public sealed record Lowered(UInt128 Digest, Work Work, Seq<UInt128> Edges, bool Constant);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Plan {
    private sealed record Walk(Seq<UInt128> Order, HashMap<UInt128, Lowered> Nodes);

    public static Seq<Node> Of(PassGraph graph, PixelPass root, Func<UInt128, Option<IMTLTexture>> cached) {
        UInt128 top = graph.Digest(root);
        Walk walk = Reached(graph, new Walk([], []), top, cached);
        HashMap<UInt128, Seq<UInt128>> readers = walk.Order.Fold(HashMap<UInt128, Seq<UInt128>>(), (held, digest) =>
            walk.Nodes[digest].Edges.Fold(held, (state, edge) => state.AddOrUpdate(edge, found => found.Add(digest), Seq(digest))));
        Func<UInt128, bool> absorbed = digest => Absorbed(graph, walk, readers, digest);
        Seq<Lowered> kept = walk.Order.Filter(digest => !absorbed(digest)).Map(digest => Merged(graph, walk, absorbed, digest)).Strict();
        FrozenDictionary<UInt128, int> index = kept.Index().ToFrozenDictionary(static entry => entry.Item.Digest, static entry => entry.Index);
        Seq<Seq<int>> inputs = kept.Map(entry => entry.Edges.Map(edge => index[edge]).Strict()).Strict();
        HashMap<int, int> counts = inputs.Fold(HashMap<int, int>(), static (held, edges) => edges.Fold(held, static (state, at) => state.AddOrUpdate(at, static count => count + 1, 1)));
        return toSeq(kept.Index()).Map(entry => new Node(
            entry.Item.Digest,
            entry.Item.Work,
            inputs[entry.Index],
            counts.Find(entry.Index).IfNone(0) + (entry.Item.Digest == top ? 1 : 0),
            entry.Item.Constant)).Strict();
    }

    // --- [WALK]

    private static Walk Reached(PassGraph graph, Walk walk, UInt128 digest, Func<UInt128, Option<IMTLTexture>> cached) =>
        walk.Nodes.ContainsKey(digest)
            ? walk
            : cached(digest).Match(
                Some: texture => Added(walk, new Lowered(digest, new Work.Cached(texture), [], Constant: true)),
                None: () => graph.Found(digest) switch {
                    var lowered => Added(lowered.Edges.Fold(walk, (visited, edge) => Reached(graph, visited, edge, cached)), lowered),
                });

    private static Walk Added(Walk walk, Lowered lowered) => new(walk.Order.Add(lowered.Digest), walk.Nodes.Add(lowered.Digest, lowered));

    internal static Seq<PixelPass> Created(Work work) =>
        work.Switch<Seq<PixelPass>>(
            frame: static _ => [],
            guide: static _ => [],
            data: static _ => [],
            cached: static _ => [],
            program: static program => program.Steps.Bind(Sources),
            library: static library => Sources(library.Kernel),
            product: static _ => [],
            filtered: static filtered => Calls.Lights(filtered.Pass.Filter),
            measured: static _ => [],
            convolved: static _ => [],
            spectrum: static _ => [],
            sorted: static _ => [],
            palettized: static _ => [],
            glyphs: static _ => [],
            denoised: static _ => []);

    private static Seq<PixelPass> Sources(Call call) =>
        call.Terms.Bindings.Map(static binding => binding.Source.Switch<Option<PixelPass>>(
            pass: static held => held.Source,
            texels: static _ => None,
            lattice: static _ => None,
            curve: static _ => None)).Somes();

    internal static bool Constant(Work work, Seq<bool> inputs) => work is not (Work.Frame or Work.Guide) && inputs.ForAll(identity);

    internal static PixelPass Resolved(PixelPass pass) =>
        pass switch {
            PixelPass.Image image => new PixelPass.Positional(new PixelPass.Data(image.Source), new PositionalOperation.Premultiply()),
            PixelPass.Point { Transform.Steps.IsEmpty: true } point => Resolved(point.Input),
            PixelPass.Quantized { Scheme: QuantizationScheme.Jpeg { Encoding: not Transfer.Linear } jpeg } quantized => new PixelPass.Point(
                new PixelPass.Quantized(new PixelPass.Point(quantized.Input, jpeg.Encoding.Encode), jpeg with { Encoding = new Transfer.Linear() }), jpeg.Encoding.Decode),
            PixelPass.Measured { Input: not PixelPass.Positional { Operation: PositionalOperation.Unpremultiply } } measured => new PixelPass.Measured(Unpremultiplied(measured.Input), Compared(measured.Measurement)),
            _ => pass,
        };

    private static PixelPass Unpremultiplied(PixelPass pass) => new PixelPass.Positional(pass, new PositionalOperation.Unpremultiply());

    private static Measurement Compared(Measurement measurement) => measurement is Measurement.Comparison comparison ? new Measurement.Comparison(Unpremultiplied(comparison.Reference)) : measurement;

    // --- [FUSION]

    private static bool Absorbed(PassGraph graph, Walk walk, HashMap<UInt128, Seq<UInt128>> readers, UInt128 digest) =>
        walk.Nodes[digest] is { Work: Work.Program } inner
        && readers.Find(digest).Case is Seq<UInt128> { Count: 1 } single
        && walk.Nodes[single[0]] is { Work: Work.Program outer } lowered
        && graph.Digest(outer.Source) == digest
        && lowered.Constant == inner.Constant
        && !outer.Steps.Bind(Sources).Exists(source => graph.Digest(source) == digest);

    private static Lowered Merged(PassGraph graph, Walk walk, Func<UInt128, bool> absorbed, UInt128 digest) =>
        walk.Nodes[digest] switch {
            { Work: Work.Program outer } lowered when absorbed(graph.Digest(outer.Source)) && Merged(graph, walk, absorbed, graph.Digest(outer.Source)) is { Work: Work.Program inner } prefix =>
                lowered with { Work = new Work.Program(inner.Source, Joined(inner.Steps, outer.Steps)), Edges = (prefix.Edges + lowered.Edges.Filter(edge => edge != prefix.Digest)).Distinct() },
            var lowered => lowered,
        };

    private static Seq<Call> Joined(Seq<Call> inner, Seq<Call> outer) =>
        ReferenceEquals(inner.Last.Case, Calls.Premultiply) && ReferenceEquals(outer.Head.Case, Calls.Unpremultiply) ? inner.Take(inner.Count - 1) + outer.Tail : inner + outer;

    // --- [LOWERING]

    internal static Work Lowering(PixelPass pass) =>
        pass.Switch<Work>(
            frame: static _ => new Work.Frame(),
            guide: static guide => new Work.Guide(guide.Role),
            image: static image => Lowering(Resolved(image)),
            data: static data => new Work.Data(data.Source),
            point: static point => new Work.Program(Resolved(point.Input), Calls.Unpremultiply.Cons(point.Transform.Steps.Bind(step => Calls.Color(step, point.Input))).Add(Calls.Premultiply)),
            positional: static positional => new Work.Program(Resolved(positional.Input), [Calls.Positional(positional.Operation)]),
            filtered: static filtered => new Work.Filtered(filtered),
            warped: static warped => new Work.Library(Calls.Warped(warped), [warped.Input], None),
            generated: static generated => Calls.Generated(generated.Field).Match<Work>(
                Some: call => new Work.Library(call, [], Some(generated.Extent)),
                None: () => generated.Field is ProceduralField.Glyphs glyphs ? new Work.Glyphs(glyphs, generated.Extent) : new Work.Spectrum(generated)),
            convolved: static convolved => new Work.Convolved(convolved),
            composited: static composited => new Work.Library(Calls.Composited(composited), [composited.Backdrop, composited.Layer], None),
            measured: static measured => new Work.Measured(measured),
            quantized: static quantized => quantized.Scheme.Switch<PixelPass.Quantized, Work>(quantized,
                uniform: static (owner, uniform) => uniform.Method.Pattern.Match<Work>(
                    Left: _ => new Work.Program(Resolved(owner.Input), [Calls.Unpremultiply, Calls.Uniform(uniform), Calls.Premultiply]),
                    Right: _ => new Work.Library(Calls.Uniform(uniform), [owner.Input], None)),
                posterized: static (owner, posterized) => new Work.Program(Resolved(owner.Input), [Calls.Unpremultiply, Calls.Posterized(posterized), Calls.Premultiply]),
                palette: static (owner, palette) => new Work.Palettized(owner.Input, palette),
                jpeg: static (owner, jpeg) => new Work.Library(Calls.Jpeg(jpeg), [owner.Input], None)),
            sorted: static sorted => new Work.Sorted(sorted),
            denoised: static denoised => new Work.Denoised(denoised),
            kernel: static kernel => new Work.Product(kernel));
}
