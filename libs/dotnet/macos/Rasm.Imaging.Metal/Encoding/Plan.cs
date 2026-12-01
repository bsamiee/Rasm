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
    public sealed record Image(ImageSource Source) : Work;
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

public sealed record Node(PixelPass Pass, Work Work, Seq<int> Inputs, int Readers, bool Constant);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Plan {
    private sealed record Lowered(Work Work, Seq<PixelPass> Edges, bool Constant);

    private sealed record Walk(Seq<PixelPass> Order, HashMap<PixelPass, Lowered> Lowered);

    public static Seq<Node> Of(PixelPass root, Func<PixelPass, Option<IMTLTexture>> cached) {
        PixelPass top = Resolved(root);
        Walk walk = Visited(new Walk([], []), top, cached);
        HashMap<PixelPass, int> readers = walk.Order.Bind(pass => walk.Lowered[pass].Edges).Add(top)
            .Fold(HashMap<PixelPass, int>(), static (counts, pass) => counts.AddOrUpdate(pass, static count => count + 1, 1));
        Func<PixelPass, bool> absorbed = pass => Absorbed(walk, readers, pass);
        Seq<(PixelPass Pass, Lowered Lowered)> kept = walk.Order.Filter(pass => !absorbed(pass)).Map(pass => (pass, Merged(walk, absorbed, pass)));
        FrozenDictionary<PixelPass, int> index = kept.Index().ToFrozenDictionary(static entry => entry.Item.Pass, static entry => entry.Index);
        Seq<Seq<int>> inputs = kept.Map(entry => entry.Lowered.Edges.Map(edge => index[edge]));
        return kept.Zip(inputs).Map(entry => new Node(
            entry.First.Pass,
            entry.First.Lowered.Work,
            entry.Second,
            inputs.Fold(entry.First.Pass == top ? 1 : 0, (count, read) => read.Exists(at => at == index[entry.First.Pass]) ? count + 1 : count),
            entry.First.Lowered.Constant));
    }

    // --- [WALK]

    private static Walk Visited(Walk walk, PixelPass pass, Func<PixelPass, Option<IMTLTexture>> cached) =>
        walk.Lowered.ContainsKey(pass)
            ? walk
            : cached(pass).Match(
                Some: texture => new Walk(walk.Order.Add(pass), walk.Lowered.Add(pass, new Lowered(new Work.Cached(texture), [], Constant: true))),
                None: () => Lowering(pass) switch {
                    var work => Edges(pass, work) switch {
                        var edges => edges.Fold(walk, (visited, edge) => Visited(visited, edge, cached)) switch {
                            var visited => new Walk(visited.Order.Add(pass), visited.Lowered.Add(pass, new Lowered(work, edges, Constant(work, edges.Map(edge => visited.Lowered[edge].Constant))))),
                        },
                    },
                });

    private static Seq<PixelPass> Edges(PixelPass pass, Work work) => (pass.Inputs + Created(work)).Map(Resolved).Distinct();

    private static Seq<PixelPass> Created(Work work) =>
        work.Switch<Seq<PixelPass>>(
            frame: static _ => [],
            guide: static _ => [],
            image: static _ => [],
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

    private static bool Constant(Work work, Seq<bool> inputs) => work is not (Work.Frame or Work.Guide or Work.Image { Source: ImageSource.File } or Work.Data { Source: ImageSource.File }) && inputs.ForAll(identity);

    internal static PixelPass Resolved(PixelPass pass) =>
        pass switch {
            PixelPass.Point { Transform.Steps.IsEmpty: true } point => Resolved(point.Input),
            PixelPass.Quantized { Scheme: QuantizationScheme.Jpeg { Encoding: not Transfer.Linear } jpeg } quantized => new PixelPass.Point(
                new PixelPass.Quantized(new PixelPass.Point(quantized.Input, jpeg.Encoding.Encode), jpeg with { Encoding = new Transfer.Linear() }), jpeg.Encoding.Decode),
            PixelPass.Measured { Input: not PixelPass.Positional { Operation: PositionalOperation.Unpremultiply } } measured => new PixelPass.Measured(Straight(measured.Input), Compared(measured.Measurement)),
            _ => pass,
        };

    private static PixelPass Straight(PixelPass pass) => new PixelPass.Positional(pass, new PositionalOperation.Unpremultiply());

    private static Measurement Compared(Measurement measurement) => measurement is Measurement.Comparison comparison ? new Measurement.Comparison(Straight(comparison.Reference)) : measurement;

    // --- [FUSION]

    private static bool Absorbed(Walk walk, HashMap<PixelPass, int> readers, PixelPass pass) =>
        walk.Lowered[pass] is { Work: Work.Program } inner
        && readers.Find(pass) == Some(1)
        && walk.Order.Exists(reader => walk.Lowered[reader] is { Work: Work.Program outer } lowered
            && outer.Source == pass
            && lowered.Constant == inner.Constant
            && !outer.Steps.Bind(Sources).Exists(source => Resolved(source) == pass));

    private static Lowered Merged(Walk walk, Func<PixelPass, bool> absorbed, PixelPass pass) =>
        walk.Lowered[pass] switch {
            { Work: Work.Program outer } lowered when absorbed(outer.Source) && Merged(walk, absorbed, outer.Source) is { Work: Work.Program inner } prefix =>
                lowered with { Work = new Work.Program(inner.Source, Joined(inner.Steps, outer.Steps)), Edges = (prefix.Edges + lowered.Edges.Filter(edge => edge != outer.Source)).Distinct() },
            var lowered => lowered,
        };

    private static Seq<Call> Joined(Seq<Call> inner, Seq<Call> outer) =>
        inner.Last == Some(Calls.Premultiply) && outer.Head == Some(Calls.Unpremultiply) ? inner.Take(inner.Count - 1) + outer.Tail : inner + outer;

    // --- [LOWERING]

    private static Work Lowering(PixelPass pass) =>
        pass.Switch<Work>(
            frame: static _ => new Work.Frame(),
            guide: static guide => new Work.Guide(guide.Role),
            image: static image => new Work.Image(image.Source),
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
                threshold: static (owner, threshold) => new Work.Program(Resolved(owner.Input), [Calls.Unpremultiply, Calls.Threshold(threshold), Calls.Premultiply]),
                diffused: static (owner, diffused) => new Work.Library(Calls.Diffused(diffused), [owner.Input], None),
                palette: static (owner, palette) => new Work.Palettized(owner.Input, palette),
                jpeg: static (owner, jpeg) => new Work.Library(Calls.Jpeg(jpeg), [owner.Input], None)),
            sorted: static sorted => new Work.Sorted(sorted),
            denoised: static denoised => new Work.Denoised(denoised),
            kernel: static kernel => new Work.Product(kernel));
}
