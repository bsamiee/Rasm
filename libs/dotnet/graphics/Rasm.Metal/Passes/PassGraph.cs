using System.Collections.Generic;
using System.IO.Hashing;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Warping;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Node(
    UInt128 Digest, Work Work, Seq<UInt128> Inputs, int Readers, Option<Seq<UInt128>> Bound, Option<TextureKey> Key,
    Seq<TextureKey> Ancestors = default, HashMap<UInt128, UInt128> Stamps = default) {
    internal bool Constant => Bound.Exists(static bound => bound.IsEmpty);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PassGraph {
    private readonly Func<ImageSource, Fin<UInt128>> _content;
    private readonly Option<FramePixels> _supplied;
    private LanguageExt.HashSet<UInt128> _outputs;

    private PassGraph(Func<ImageSource, Fin<UInt128>> content, Option<FramePixels> supplied) => (_content, _supplied) = (content, supplied);

    // --- [DIGESTS]

    private readonly Dictionary<PixelPass, UInt128> _digests = [with(ReferenceEqualityComparer.Instance)];
    private readonly OrderedDictionary<UInt128, Node> _lowered = [];
    private ImmutableHashSet<UInt128> _retained = [];

    internal static Fin<PassGraph> Lowered(PixelPass root, Seq<PixelPass.Measured> readings, Func<ImageSource, Fin<UInt128>> content, Option<FramePixels> supplied = default) {
        PassGraph graph = new(content, supplied);
        return root.Cons(readings.Map<PixelPass>(static reading => reading)).Traverse(graph.Digest).As().Map(outputs => {
            graph._outputs = toHashSet(outputs);
            return graph;
        });
    }

    private UInt128 Retain(UInt128 digest) {
        _retained = _retained.Add(digest);
        return digest;
    }

    internal Fin<UInt128> Digest(PixelPass pass)
        => _digests.TryGetValue(pass, out UInt128 known)
            ? known
            : Monad.recur(
                new Walk([(pass, false)], ImmutableHashSet.Create<PixelPass>(ReferenceEqualityComparer.Instance)),
                walk => Advanced(walk, pass)).As();

    private Fin<Next<Walk, UInt128>> Advanced(Walk walk, PixelPass root)
        => walk.Stack switch {
            [] => Next.Done<Walk, UInt128>(_digests[root]),
            [(var held, true), ..] => Digested(held).Map(_ => Next.Loop<Walk, UInt128>(walk with { Stack = walk.Stack.Tail })),
            [(var held, false), ..] when walk.Seen.Contains(held) || _digests.ContainsKey(held)
                => Next.Loop<Walk, UInt128>(walk with { Stack = walk.Stack.Tail }),
            [(var held, false), ..] => Next.Loop<Walk, UInt128>(walk with {
                Stack = Optical(held).Match(Some: static convolved => Seq(convolved.Input), None: () => StructuralHash.Inputs(held))
                    .Map(static input => (Pass: input, Expanded: false)) + (Pass: held, Expanded: true).Cons(walk.Stack.Tail),
                Seen = walk.Seen.Add(held),
            }),
        };

    private Fin<UInt128> Digested(PixelPass pass) => _digests.TryGetValue(pass, out UInt128 known) ? known : Lowering(pass).Map(digest => _digests[pass] = digest);

    private sealed record Walk(Seq<(PixelPass Pass, bool Expanded)> Stack, ImmutableHashSet<PixelPass> Seen);

    private Fin<UInt128> Lower(PixelPass pass, Work work)
        => HashWork(pass, work).Map(hashed => {
            UInt128 key = hashed.Digest.GetCurrentHashAsUInt128();
            Seq<UInt128> inputs = hashed.Edges.Distinct().Strict();
            Option<Seq<UInt128>> bound = work switch {
                Work.Supplied => Some(Seq(key)),
                Work.Render { Stable: false } => None,
                Work.Data or Work.Cached or Work.FusedChain or Work.Kernel or Work.Render =>
                    inputs.Traverse(input => _lowered[input].Bound).As().Map(static dependencies => dependencies.Flatten().Distinct().Strict()),
            };
            _lowered.TryAdd(key, new Node(key, work, inputs, Readers: 0, bound, Key: None));
            return work is Work.Render { Retain: true } ? Retain(key) : key;
        });

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashWork(PixelPass self, Work work)
        => work switch {
            Work.FusedChain chain => Digest(chain.Source).Bind(source =>
                chain.Steps.FoldM((Digest: new XxHash128().Integer(1).Integer(source).Integer(chain.Steps.Count), Edges: Seq(source)), HashDispatch).As()),
            Work.Kernel kernel => HashKernel(kernel),
            Work.Render render => render.Digest(new StructuralHash(self, Digest, _content)),
            Work.Supplied or Work.Data or Work.Cached => new StructuralHash(self, Digest, _content).Appended((new XxHash128(), []), work),
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashKernel(Work.Kernel kernel) {
        XxHash128 identity = new XxHash128().Integer(2).Integer(kernel.Textures.Count)
            .Sequence(kernel.Tables, static (written, table) => written.Digest(TexturePool.Digest(table)))
            .Optional(kernel.Extent, static (written, extent) => written.ExtentValue(extent))
            .Optional(kernel.Coded, static (written, coded) => written.ExtentValue(coded.Extent).Flag(coded.Resampling.IsSome));
        return from dispatch in HashDispatch((identity, []), kernel.Dispatch)
               from sources in kernel.Textures.FoldM(dispatch, HashPass).As()
               from sampled in kernel.Coded.Bind(static coded => coded.Resampling).Match(
                   Some: steps => (steps.Into + steps.Back).FoldM(
                       (Digest: sources.Digest.Integer(steps.Into.Count).Integer(steps.Back.Count), sources.Edges), HashDispatch).As(),
                   None: () => sources)
               select sampled;
    }

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashDispatch((XxHash128 Digest, Seq<UInt128> Edges) held, KernelDispatch dispatch)
        => dispatch.Parameters.Bindings.FoldM(
            (Digest: held.Digest.Integer(StructuralHash.s_library(dispatch.Library)).Text(dispatch.Function).Bytes(dispatch.Parameters.Bytes.Span)
                .Integer(dispatch.WorkUnits).Flag(dispatch.SupportsRegions).Flag(dispatch.Vertical).Integer(dispatch.Block.Width).Integer(dispatch.Block.Height)
                .Optional(dispatch.GroupLimit, static (digest, limit) => digest.Integer(limit.Width).Integer(limit.Height).Integer(limit.Depth))
                .Optional(dispatch.ThreadgroupMemory, static (digest, length) => digest.Integer(length))
                .Integer(dispatch.Parameters.Bindings.Count), held.Edges),
            (written, binding) => binding.Source switch {
                PixelPass pass => HashPass((written.Digest.Integer(binding.Offset).Integer(0), written.Edges), pass),
                MPSImage => Fault.Of(ImagingReason.Unsupported, binding.Source),
                Fin<PixelTable> table => table.Map(value => (written.Digest.Integer(binding.Offset).Integer(1).Integer(TexturePool.Digest(value)), written.Edges)),
                Lut3D lattice => (written.Digest.Integer(binding.Offset).Integer(2).Integer(TexturePool.Digest(lattice)), written.Edges),
                Lut1D curve => (written.Digest.Integer(binding.Offset).Integer(3).Integer(TexturePool.Digest(curve)), written.Edges),
            }).As();

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashPass((XxHash128 Digest, Seq<UInt128> Edges) held, PixelPass pass)
        => Digest(pass).Map(edge => (held.Digest.Integer(edge), held.Edges.Add(edge)));

    // --- [CONTENT]

    internal Seq<(Node Node, bool Required)> Identified() {
        LanguageExt.HashSet<UInt128> required = toHashSet(_retained.SelectMany(digest => _lowered[digest].Bound.ToSeq().Flatten()));
        return toSeq(_lowered.Values).Filter(static node => node.Work is Work.Supplied).Map(node => (node, required.Contains(node.Digest))).Strict();
    }

    private static Option<TextureKey> Key(Node node, Option<Seq<(UInt128 Digest, UInt128 Value)>> stamps)
        => node.Work is Work.Supplied or Work.Render { CacheOutput: false } ? None
            : node.Work is Work.Data { Source: ImageSource.File file } ? Some(new TextureKey(typeof(ImageSource.File), TexturePool.PathDigest(file), Content: node.Digest))
            : stamps.Map(held => TextureKey.Pass(node.Digest) with {
                Content = held.IsEmpty ? default : held.Fold(new XxHash128(), static (digest, stamp) => digest.Integer(stamp.Value)).GetCurrentHashAsUInt128(),
            });

    private Option<Seq<(UInt128 Digest, UInt128 Value)>> Stamps(Node node, HashMap<UInt128, UInt128> contents)
        => node.Bound.Filter(bound => bound.IsEmpty || _retained.Contains(node.Digest))
            .Bind(bound => bound.Traverse(digest => contents.Find(digest).Map(value => (digest, value))).As());

    // --- [SCHEDULE]

    internal Seq<Node> Compiled(HashMap<UInt128, UInt128> contents, Func<TextureKey, Option<IMTLTexture>> cached) {
        Seq<Node> lowered = toSeq(_lowered.Values);
        HashMap<UInt128, Node> lineage = lowered.Fold(HashMap<UInt128, Node>(), (held, node) => {
            Option<Seq<(UInt128 Digest, UInt128 Value)>> stamps = Stamps(node, contents);
            return held.Add(node.Digest, node with {
                Key = Key(node, stamps),
                Ancestors = node.Inputs.Bind(input => held[input].Key.ToSeq() + held[input].Ancestors).Distinct().Strict(),
                Stamps = stamps.Map(static values => toHashMap(values)).IfNone(HashMap<UInt128, UInt128>()),
            });
        });
        HashMap<UInt128, LanguageExt.HashSet<UInt128>> outputs = toHashMap(toSeq(_outputs).Map(static top => (top, HashSet<UInt128>())));
        HashMap<UInt128, Node> kept = lowered.FoldBack((Readers: outputs, Kept: HashMap<UInt128, Node>()), (held, node) =>
            (from readers in held.Readers.Find(node.Digest)
             let read = lineage[node.Digest] with { Readers = readers.Count }
             let placed = (read.Key.Bind(cached).Map(texture => read with { Work = new Work.Cached(texture), Inputs = [] }) || Fuse(read, readers, held.Kept)).IfNone(read)
             select (
                 placed.Inputs.Filter(input => !_outputs.Contains(input)).Fold(held.Readers, (reading, input) =>
                     reading.AddOrUpdate(input, found => found.TryAdd(placed.Digest), HashSet(placed.Digest))),
                 held.Kept.AddOrUpdate(placed.Digest, placed))).IfNone(held)).Kept;
        return lowered.Choose(node => kept.Find(node.Digest)).Strict();
    }

    // --- [FUSION]

    private Option<Node> Fuse(Node inner, LanguageExt.HashSet<UInt128> readers, HashMap<UInt128, Node> kept)
        => !_retained.Contains(inner.Digest) && (inner.Work, readers) is (Work.FusedChain before, { Count: 1 })
            ? kept.Find(readers.First()).Bind(outer => outer.Work is Work.FusedChain after && outer.Constant == inner.Constant && _digests.TryGetValue(after.Source,
                out UInt128 source) && source == inner.Digest
                && !after.Steps.Bind(static step => step.Parameters.Bindings).Exists(binding => binding.Source is PixelPass held && _digests.TryGetValue(held,
                    out UInt128 used) && used == inner.Digest)
                    ? Some(outer with {
                        Work = new Work.FusedChain(before.Source, Joined(before.Steps, after.Steps)),
                        Inputs = (inner.Inputs + outer.Inputs.Filter(input => input != inner.Digest)).Distinct(),
                    })
                    : None)
            : None;

    private static Seq<KernelDispatch> Joined(Seq<KernelDispatch> inner, Seq<KernelDispatch> outer)
        => inner.Last == PixelKernels.Premultiply && outer.Head == PixelKernels.Unpremultiply ? inner.Init + outer.Tail : inner + outer;

    // --- [LOWERING]

    private static Seq<KernelDispatch> Straight(Seq<KernelDispatch> steps) => PixelKernels.Unpremultiply.Cons(steps).Add(PixelKernels.Premultiply);

    private static Seq<KernelDispatch> ColorSteps(ColorTransform transform, PixelPass input)
        => ColorKernels.Encode(transform, input) switch { [] => [], var steps => Straight(steps) };

    private static Work.Kernel Jpeg(QuantizationScheme.Jpeg jpeg, PixelPass input, Option<(Seq<KernelDispatch> Into, Seq<KernelDispatch> Back)> resampling)
        => new(
            Parameters.Of(new Jpeg_parameters {
                quality = jpeg.Codec.Quality, color = jpeg.Codec.Color.Map(
                    luminance: Jpeg_color_code.luminance, ratio444: Jpeg_color_code.ratio444, ratio422: Jpeg_color_code.ratio422, ratio420: Jpeg_color_code.ratio420,
                    ratio411: Jpeg_color_code.ratio411, ratio410: Jpeg_color_code.ratio410, rgb: Jpeg_color_code.rgb, cmyk: Jpeg_color_code.cmyk, ycck: Jpeg_color_code.ycck), generations = jpeg.Generations, has_coded = jpeg.Coded.IsSome.Flag,
                width = (uint)jpeg.Coded.Map(static coded => coded.Width).IfNone(0), height = (uint)jpeg.Coded.Map(static coded => coded.Height).IfNone(0),
            }).Called(KernelPrograms.Named(jpeg)) with { WorkUnits = 576L * long.Max(jpeg.Generations, 1) },
            [input]) {
            Coded = jpeg.Coded.Map(coded => (coded, resampling)),
        };

    private static PixelPass.Positional Unpremultiplied(PixelPass pass) => new(pass, new PositionalOperation.Unpremultiply());

    private static Measurement Compared(Measurement measurement)
        => measurement switch {
            Measurement.Comparison comparison => comparison with { Reference = Unpremultiplied(comparison.Reference) },
            Measurement.Reach reach => reach with { Reference = Unpremultiplied(reach.Reference) },
            _ => measurement,
        };

    private Fin<UInt128> Lowering(PixelPass pass)
        => pass switch {
            PixelPass.Retained retained => Digest(retained.Input).Map(Retain),
            PixelPass.Frame frame => Lower(frame, _supplied.Bind(static held => held.Frame).Map<Work>(static pixels =>
                new Work.Data(new ImageSource.Frame(pixels))).IfNone(static () => new Work.Supplied())),
            PixelPass.Guide guide => Lower(
                guide, _supplied.Bind(held => held.Guides.Find(guide.Role)).Map<Work>(static pixels => new Work.Data(new ImageSource.Frame(pixels))).IfNone(() =>
                    new Work.Supplied(Some(guide.Role)))),
            PixelPass.Image image => Lower(image, new Work.Data(image.Source)),
            PixelPass.Point { Transform: ColorTransform.Sequence sequence } point when !sequence.Statistics.IsEmpty
                => Digest(sequence.Steps.Fold(point.Input, static (pass, step) => new PixelPass.Point(pass, step))),
            PixelPass.Point point => ColorSteps(point.Transform, point.Input) switch {
                [] => Digest(point.Input),
                var steps => Lower(point, new Work.FusedChain(point.Input, steps)),
            },
            PixelPass.Positional positional => positional.Operation switch {
                PositionalOperation.Unpremultiply when positional.Input is PixelPass.Positional { Operation: PositionalOperation.Premultiply } paired => Digest(paired.Input),
                PositionalOperation.EdgeSource { Source: EdgeSource.Color } => Digest(positional.Input),
                var operation => PixelKernels.Positional(operation, positional.Input).Bind(step => Lower(positional, new Work.FusedChain(positional.Input, [step]))),
            },
            PixelPass.Filtered filtered => Lower(filtered, Filtering.Plan(filtered)),
            PixelPass.Warped warped => WarpMaps.Encode(warped).Bind(dispatch => Lower(warped, new Work.Kernel(dispatch, [warped.Input]))),
            PixelPass.Generated { Field: ProceduralField.NoiseLayer layer } generated when layer.Source.Basis is not NoiseBasis.White =>
                Sampled(generated, frame => layer with { Frame = frame * layer.Frame },
                    layer.Flame.IsSome ? 3 : layer.Leaks.IsSome || layer.Source.Basis is NoiseBasis.Voronoi ? 2 : 1,
                    double.Min(double.Abs(layer.Source.ScaleX), double.Abs(layer.Source.ScaleY))),
            PixelPass.Generated { Field: ProceduralField.Starfield stars } generated => Sampled(generated, frame => stars with { Frame = frame * stars.Frame }, 2),
            PixelPass.Generated { Field: ProceduralField.Bolt bolt } generated => Sampled(generated, frame => bolt with { Frame = frame * bolt.Frame }),
            PixelPass.Generated { Field: ProceduralField.Surface { Glass: GlassSurface.Raindrops } drops } generated => Sampled(generated, _ => drops, 3),
            PixelPass.Generated { Field: ProceduralField.Particles motes } generated =>
                Sampled(generated, _ => motes, motes.Shutter > 0d ? 3 : 2),
            PixelPass.Generated generated => ProceduralKernels.Generated(generated).Bind(work => Lower(generated, work)),
            PixelPass.Convolved convolved => Optical(convolved).Match(
                Some: optical => Scattered(optical).Bind(work => Lower(convolved, work)),
                None: () => Lower(convolved, Work.Transform(convolved.Input, convolved, static (scope, pass, source, destination) =>
                    scope.Image(pass.Spread).Bind(spread => Fourier.Convolved(scope, source, spread, pass, destination))))),
            PixelPass.Composited composited => Lower(composited, new Work.Kernel(PixelKernels.Composited(composited), [composited.Backdrop, composited.Layer])),
            PixelPass.Measured { Measurement: Measurement.Scope { Kind: Scope.Chromaticity { Signal.Transfer: not Transfer.Linear } chromaticity } } measured =>
                Digest(new PixelPass.Measured(
                new PixelPass.Point(measured.Input, chromaticity.Signal.Transfer.Decode), new Measurement.Scope(chromaticity with {
                    Signal = chromaticity.Signal with { Transfer = new Transfer.Linear() },
                }))),
            PixelPass.Measured { Measurement: Measurement.Tones or Measurement.Clipping or Measurement.Scope { Kind: Scope.Histogram } } measured =>
                Lower(measured, Statistics.Plan(measured.Input, measured.Measurement)),
            PixelPass.Measured measured => Lower(measured, Statistics.Plan(Unpremultiplied(measured.Input), Compared(measured.Measurement))),
            PixelPass.Quantized owner => owner.Scheme switch {
                QuantizationScheme.Uniform uniform => Lower(owner, uniform.Method.Pattern.Match<Work>(
                    Left: _ => new Work.FusedChain(owner.Input, Straight([QuantizationKernels.Uniform(uniform)])),
                    Right: _ => new Work.Kernel(QuantizationKernels.Uniform(uniform), [owner.Input]))),
                QuantizationScheme.Posterized posterized => Lower(owner, new Work.FusedChain(owner.Input, Straight([QuantizationKernels.Posterized(posterized)]))),
                QuantizationScheme.Palette palette => Lower(owner, Work.Transform(owner.Input, (Palette: palette, Dither: QuantizationKernels.Palette(palette)),
                    static (scope, state, source, destination) => CoreImageRendering.Palettized(scope, state.Palette, state.Dither, source, destination))),
                QuantizationScheme.Jpeg { Generations: <= 0, Coded.IsNone: true } => Digest(owner.Input),
                QuantizationScheme.Jpeg { Generations: > 0, Encoding: not Transfer.Linear } jpeg =>
                    Digest(new PixelPass.Point(new PixelPass.Quantized(new PixelPass.Point(owner.Input, jpeg.Encoding.Encode), jpeg with {
                        Encoding = new Transfer.Linear(),
                    }), jpeg.Encoding.Decode)),
                QuantizationScheme.Jpeg { Generations: > 0 } jpeg => Lower(owner, Jpeg(jpeg, owner.Input, None)),
                QuantizationScheme.Jpeg jpeg => Lower(owner, Jpeg(jpeg, owner.Input, Some((ColorSteps(jpeg.Encoding.Encode, owner.Input),
                    ColorSteps(jpeg.Encoding.Decode, owner.Input))))),
            },
            PixelPass.Sorted { Order: SortOrder.Spans { Direction.Transposed: true } spans } sorted => Digest(spans.Pass(sorted.Input)),
            PixelPass.Sorted sorted => Lower(sorted, Work.Transform(sorted.Input, sorted.Order, Sorting.Sorted)),
            PixelPass.Denoised denoised => Lower(denoised, Work.Transform(denoised.Input, denoised, Denoiser.Denoised,
                retain: denoised.Filter is DenoiseFilter.Beauty or DenoiseFilter.Lightmap)),
            PixelPass.Upscaled upscaled => Lower(upscaled, Work.Transform(upscaled.Input, upscaled, Upscaling.Encode,
                static (pass, _) => pass.Extent, stable: upscaled.Method is UpscaleMethod.Spatial)),
            PixelPass.Kernel kernel => Lower(kernel, KernelPrograms.Kernel(kernel.Function, kernel.Arguments) with { Extent = Some(kernel.Extent) }),
        };

    private Fin<UInt128> Sampled(PixelPass.Generated pass, Func<Matrix3x2, ProceduralField> field, int spacing = 1, double period = 1d) {
        PixelExtent extent = pass.Extent;
        int rate = extent.ShortSide / PixelExtent.Reference.ShortSide;
        int step = int.Min(rate * spacing, int.CreateSaturating(period * extent.ShortSide / 16d));
        return rate < 2 || step < 2
            ? ProceduralKernels.Generated(pass).Bind(work => Lower(pass, work))
            : PixelExtent.Validated(extent.Width / step, extent.Height / step).Bind(size => {
                Vector2 scale = extent.Point(Vector2.One) / size.Point(Vector2.One);
                Matrix3x2 pixels = Matrix3x2.CreateScale(scale) * Matrix3x2.CreateTranslation((scale - Vector2.One) / 2f);
                return Digest(new PixelPass.Kernel(new PixelKernel(typeof(KernelDispatch).Assembly, "cubic_upsample"), [new PixelPass.Generated(size, field(pixels))], extent));
            });
    }

    private static Option<(PixelPass Input, PixelExtent Frame, PointSpread Function, WrapMode Border)> Optical(PixelPass pass)
        => pass is PixelPass.Convolved {
            Spread: PixelPass.Generated { Extent: var extent, Field: ProceduralField.Spread { Function: PointSpread.Veiling or PointSpread.Diffraction } field },
        } convolved && extent.ShortSide >= PixelExtent.Reference.ShortSide
            ? Some((convolved.Input, extent, field.Function, convolved.Border))
            : None;

    private static Fin<Work> Scattered((PixelPass Input, PixelExtent Frame, PointSpread Function, WrapMode Border) optical) {
        int width = optical.Frame.Width / 2 + 1;
        int height = optical.Frame.Height / 2 + 1;
        int step = int.Max(2, int.Min(width, height) / (PixelExtent.Reference.ShortSide / (optical.Function is PointSpread.Diffraction ? 6 : 3)));
        int columns = width / step;
        int rows = height / step;
        int support = optical.Function is PointSpread.Diffraction ? int.Max(1, int.Min(columns, rows) / 4) : int.Max(columns, rows);
        Fin<PointSpread> scaled = optical.Function switch {
            PointSpread.Diffraction diffraction => diffraction with { Airy = diffraction.Airy * rows / height },
            PointSpread.Veiling veiling => veiling with { DegreesPerPixel = veiling.DegreesPerPixel * width / columns },
            PointSpread.Bokeh bokeh => Fault.Of(ImagingReason.Unsupported, bokeh),
        };
        return from size in PixelExtent.Validated(columns, rows)
               from kernel in PixelExtent.Validated(2 * int.Min(columns, support) - 1, 2 * int.Min(rows, support) - 1)
               from spread in scaled
               select Work.Transform(optical.Input, (Spread: new PixelPass.Generated(kernel, new ProceduralField.Spread(spread)), Size: size, optical.Border), Fourier.Optical);
    }
}
