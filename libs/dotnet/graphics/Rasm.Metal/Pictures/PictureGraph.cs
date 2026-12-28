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
using Rasm.Metal.Denoising;
using Rasm.Metal.Frames;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;
using Rasm.Metal.Textures;
using TinyEXR;

namespace Rasm.Metal.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Node(
    UInt128 Digest, Work Work, Seq<UInt128> Inputs, int Readers, Option<Seq<UInt128>> Bound, Option<TextureKey> Key,
    Seq<TextureKey> Ancestors = default, HashMap<UInt128, UInt128> Stamps = default) {
    internal bool Constant => Bound.Exists(static bound => bound.IsEmpty);
}

internal sealed class PictureGraph {
    private readonly Func<ImageSource, Fin<UInt128>> _content;
    private readonly Option<FramePixels> _supplied;
    private LanguageExt.HashSet<UInt128> _outputs;

    private readonly Dictionary<PixelPass, UInt128> _digests = [with(ReferenceEqualityComparer.Instance)];
    private readonly OrderedDictionary<UInt128, Node> _lowered = [];
    private ImmutableHashSet<UInt128> _retained = [];

    private PictureGraph(Func<ImageSource, Fin<UInt128>> content, Option<FramePixels> supplied) => (_content, _supplied) = (content, supplied);

    // --- [DIGESTS]

    internal static Fin<PictureGraph> Lowered(PixelPass root, Seq<PixelPass.Measured> readings, Func<ImageSource, Fin<UInt128>> content, Option<FramePixels> supplied = default) {
        PictureGraph graph = new(content, supplied);
        return root.Cons(readings.Map<PixelPass>(static reading => reading)).Traverse(graph.Digest).As().Map(outputs => {
            graph._outputs = toHashSet(outputs);
            return graph;
        });
    }

    private UInt128 Retain(UInt128 digest) {
        _retained = _retained.Add(digest);
        return digest;
    }

    internal Fin<UInt128> Digest(PixelPass root) {
        return _digests.TryGetValue(root, out UInt128 known)
            ? known
            : Monad.recur<Fin, Walk, UInt128>(
                new([(root, false)], ImmutableHashSet.Create<PixelPass>(ReferenceEqualityComparer.Instance)), Advance).As();

        Fin<Next<Walk, UInt128>> Advance(Walk walk)
            => walk.Stack switch {
                [] => Next.Done<Walk, UInt128>(_digests[root]),
                [(var pass, var expanded), ..] when _digests.ContainsKey(pass) || (!expanded && walk.Seen.Contains(pass))
                    => Next.Loop<Walk, UInt128>(walk with { Stack = walk.Stack.Tail }),
                [(var pass, true), ..] => Lowering(pass).Map(digest => {
                    _digests[pass] = digest;
                    return Next.Loop<Walk, UInt128>(walk with { Stack = walk.Stack.Tail });
                }),
                [(var pass, false), ..] => Next.Loop<Walk, UInt128>(walk with {
                    Stack = Optical(pass).Match(Some: static convolved => Seq(convolved.Input), None: () => PictureDigest.Inputs(pass))
                        .Map(static input => (Pass: input, Expanded: false)) + (Pass: pass, Expanded: true).Cons(walk.Stack.Tail),
                    Seen = walk.Seen.Add(pass),
                }),
            };
    }

    private sealed record Walk(Seq<(PixelPass Pass, bool Expanded)> Stack, ImmutableHashSet<PixelPass> Seen);

    private Fin<UInt128> Lower(PixelPass pass, Work work)
        => HashWork(pass, work).Map(hashed => {
            UInt128 key = hashed.Digest.GetCurrentHashAsUInt128();
            Seq<UInt128> inputs = hashed.Edges.Distinct().Strict();
            Option<Seq<UInt128>> bound = work switch {
                Work.Supplied => Some(Seq(key)),
                Work.Render { Stable: false } => None,
                Work.Data or Work.Cached or Work.FusedChain or Work.Layers or Work.Kernel or Work.Render =>
                    inputs.Traverse(input => _lowered[input].Bound).As().Map(static dependencies => dependencies.Flatten().Distinct().Strict()),
            };
            _lowered.TryAdd(key, new Node(key, work, inputs, Readers: 0, bound, Key: None));
            return work is Work.Render { Retain: true } ? Retain(key) : key;
        });

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashWork(PixelPass self, Work work)
        => work switch {
            Work.FusedChain chain => Digest(chain.Source).Bind(source =>
                chain.Steps.FoldM((Digest: new XxHash128().Integer(1).Integer(source).Integer(chain.Steps.Count), Edges: Seq(source)), HashDispatch).As()),
            Work.Layers layers => Digest(layers.Backdrop).Bind(backdrop =>
                layers.Drawn.FoldM((Digest: new XxHash128().Integer(3).Integer(backdrop).Integer(layers.Drawn.Count), Edges: Seq(backdrop)),
                    (held, drawn) => HashDispatch(held, drawn.Blend).Bind(written => HashPass(written, drawn.Layer))).As()),
            Work.Kernel kernel => HashKernel(kernel),
            Work.Render render => render.Digest(new PictureDigest(self, Digest, _content)),
            Work.Supplied or Work.Data or Work.Cached => new PictureDigest(self, Digest, _content).Appended((new XxHash128(), []), work),
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashKernel(Work.Kernel kernel) {
        XxHash128 identity = new XxHash128().Integer(2).Integer(kernel.Textures.Count)
            .Sequence(kernel.Tables, static (written, table) => written.Digest(TexturePool.Digest(table)))
            .Optional(kernel.Extent, static (written, extent) => written.ExtentValue(extent));
        return HashDispatch((identity, []), kernel.Dispatch).Bind(dispatch => kernel.Textures.FoldM(dispatch, HashPass).As());
    }

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashDispatch((XxHash128 Digest, Seq<UInt128> Edges) held, KernelDispatch dispatch)
        => dispatch.Parameters.Bindings.FoldM(
            (Digest: held.Digest.Integer(PictureDigest.s_library(dispatch.Library)).Text(dispatch.Function).Bytes(dispatch.Parameters.Bytes.Span).Bytes(dispatch.Companion.Span)
                .Sequence(dispatch.Constants, static (written, constant) => written.Integer(constant.Index).Integer(constant.Value))
                .Integer(dispatch.WorkUnits).Flag(dispatch.SupportsRegions).Flag(dispatch.Vertical).Flag(dispatch.WritesLayers).Integer(dispatch.Block.Width).Integer(dispatch.Block.Height)
                .Optional(dispatch.Collective, static (digest, group) => digest.Integer(group.Size.Width).Integer(group.Size.Height).Integer(group.Size.Depth).Flag(group.Exact))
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

    private Option<Node> Fuse(Node inner, LanguageExt.HashSet<UInt128> readers, HashMap<UInt128, Node> kept) {
        return _retained.Contains(inner.Digest) || readers.Count is not 1 ? None
            : from outer in kept.Find(readers.First()).Filter(outer => outer.Constant == inner.Constant)
              from work in Merged(outer.Work)
              select outer with {
                  Work = work,
                  Inputs = (inner.Inputs + outer.Inputs.Filter(input => input != inner.Digest)).Distinct(),
              };

        Option<Work> Merged(Work outer)
            => (inner.Work, outer) switch {
                (Work.FusedChain before, Work.FusedChain after) when before.Steps.Count + after.Steps.Count <= (int)Color_program_limit.steps && Reads(after.Source) && !after.Steps.Exists(Binds)
                    => new Work.FusedChain(before.Source, Joined(before.Steps, after.Steps)),
                (Work.Layers below, Work.Layers above) when below.Drawn.Count + above.Drawn.Count <= (int)Composited_limit.layers && Reads(above.Backdrop) && !above.Drawn.Exists(drawn => Reads(drawn.Layer) || Binds(drawn.Blend))
                    => new Work.Layers(below.Backdrop, below.Drawn + above.Drawn),
                _ => None,
            };

        bool Binds(KernelDispatch step) => step.Parameters.Bindings.Exists(binding => binding.Source is PixelPass pass && Reads(pass));

        bool Reads(PixelPass pass) => _digests.TryGetValue(pass, out UInt128 digest) && digest == inner.Digest;
    }

    private static Seq<KernelDispatch> Joined(Seq<KernelDispatch> inner, Seq<KernelDispatch> outer)
        => inner.Last == PixelKernels.Premultiply && outer.Head == PixelKernels.Unpremultiply ? inner.Init + outer.Tail : inner + outer;

    // --- [LOWERING]

    private static Seq<KernelDispatch> Straight(PixelPass input, Seq<KernelDispatch> steps)
        => !steps.IsEmpty && input.Content.Code() is metal_pixel_alpha.premultiplied
            ? PixelKernels.Unpremultiply.Cons(steps).Add(PixelKernels.Premultiply)
            : steps;

    private static Seq<KernelDispatch> ColorSteps(ColorTransform transform, PixelPass input) => Straight(input, ColorKernels.Encode(transform, input));

    private static Work.Kernel Jpeg(QuantizationScheme.Jpeg jpeg, PixelPass input)
        => new(
            Parameters.Of(new Jpeg_parameters {
                quality = jpeg.Codec.Quality, color = jpeg.Codec.Color.Map(
                    luminance: Jpeg_color_code.luminance, ratio444: Jpeg_color_code.ratio444, ratio422: Jpeg_color_code.ratio422, ratio420: Jpeg_color_code.ratio420,
                    ratio411: Jpeg_color_code.ratio411, ratio410: Jpeg_color_code.ratio410, rgb: Jpeg_color_code.rgb, cmyk: Jpeg_color_code.cmyk, ycck: Jpeg_color_code.ycck),
            }).Called("jpeg_generation", taps: 64L * (long)Jpeg_limit.tile_width * (long)Jpeg_limit.tile_height) with {
                Collective = Some(new ThreadgroupShape(new MTLSize((nint)Jpeg_limit.tile_width, (nint)Jpeg_limit.tile_height, 1))),
                Block = ((int)Jpeg_limit.tile_width, (int)Jpeg_limit.tile_height),
            },
            [input]);

    private static PixelPass.Point Compressed(PixelPass input, QuantizationScheme.Jpeg jpeg) {
        QuantizationScheme.Jpeg generation = jpeg with { Generations = 1, Coded = None, Encoding = new Transfer.Linear() };
        static PixelPass Resized(PixelPass pass, PixelExtent extent) => new PixelPass.Filtered(pass, new ImageFilter.Scale(extent, Sampling.Linear));
        PixelPass signal = new PixelPass.Point(input, jpeg.Encoding.Encode);
        PixelPass coded = Range(0, int.Min(jpeg.Generations, (int)Jpeg_limit.generations))
            .Fold(jpeg.Coded.Map(extent => Resized(signal, extent)).IfNone(signal), (pass, _) => new PixelPass.Quantized(pass, generation));
        PixelPass shown = jpeg.Coded.Bind(_ => jpeg.Shown).Map(extent => input.Recolored(Resized(coded, extent))).IfNone(coded);
        return new PixelPass.Point(shown, jpeg.Encoding.Decode);
    }

    private Fin<UInt128> Lowering(PixelPass pass)
        => pass switch {
            PixelPass.Retained retained => Digest(retained.Input).Map(Retain),
            PixelPass.Frame frame => Lower(frame, _supplied.Bind(static held => held.Frame).Map<Work>(static pixels =>
                new Work.Data(new ImageSource.Frame(pixels))).IfNone(static () => new Work.Supplied())),
            PixelPass.Guide guide => Lower(
                guide, _supplied.Bind(held => held.Guides.Find(guide.Role)).Map<Work>(static pixels => new Work.Data(new ImageSource.Frame(pixels))).IfNone(() =>
                    new Work.Supplied(Some(guide.Role)))),
            PixelPass.Image image => Lower(image, new Work.Data(image.Source)),
            PixelPass.Point { Transform: ColorTransform.Sequence sequence } point when !sequence.Statistics.IsEmpty || ColorSteps(sequence, point.Input).Count > (int)Color_program_limit.steps
                => Digest(sequence.Steps.Fold(point.Input, static (pass, step) => new PixelPass.Point(pass, step))),
            PixelPass.Point point => ColorSteps(point.Transform, point.Input) switch {
                [] => Digest(point.Input),
                var steps => Lower(point, new Work.FusedChain(point.Input, steps)),
            },
            PixelPass.Positional positional => positional.Operation switch {
                PositionalOperation.Unpremultiply when positional.Input is PixelPass.Positional { Operation: PositionalOperation.Premultiply } paired => Digest(paired.Input),
                PositionalOperation.EdgeSource { Source: EdgeSource.Color } => Digest(positional.Input),
                PositionalOperation.Halftone halftone => PixelKernels.Positional(halftone, positional.Input).Bind(step => Lower(positional, new Work.FusedChain(positional.Input, Straight(positional.Input, [step])))),
                var operation => PixelKernels.Positional(operation, positional.Input).Bind(step => Lower(positional, new Work.FusedChain(positional.Input, [step]))),
            },
            PixelPass.Filtered filtered => Lower(filtered, Filtering.Plan(filtered)),
            PixelPass.Warped warped => WarpMaps.Groups(warped.Samples) switch {
                [] or [_] => WarpMaps.Encode(warped).Bind(dispatch => Lower(warped, new Work.Kernel(dispatch, warped.Input.Cons(warped.Before.ToSeq())))),
                var groups => Digest(groups.Fold(warped.Before, (before, samples) =>
                    Some<PixelPass>(new PixelPass.Warped(warped.Input, samples) { Share = warped.Share, Weight = warped.Weight, Before = before })).IfNone(warped)),
            },
            PixelPass.Placed placed => WarpMaps.Encode(placed).Bind(dispatch => Lower(placed, new Work.Kernel(dispatch, [placed.Input]))),
            PixelPass.Generated { Field: ProceduralField.CloudLayer layer } generated when layer.Source.Basis is not NoiseBasis.White =>
                Sampled(generated, frame => layer with { Frame = frame * layer.Frame }, layer.Source.Basis is NoiseBasis.Voronoi ? 2 : 1,
                    double.Min(double.Abs(layer.Source.ScaleX), double.Abs(layer.Source.ScaleY))),
            PixelPass.Generated { Field: ProceduralField.Bolt bolt } generated => Sampled(generated, frame => bolt with { Frame = frame * bolt.Frame }),
            PixelPass.Generated { Field: ProceduralField.Surface { Glass: GlassSurface.Raindrops } drops } generated => Sampled(generated, _ => drops, 3),
            PixelPass.Generated { Field: ProceduralField.Particles motes } generated =>
                Sampled(generated, _ => motes, motes.Shutter > 0d ? 3 : 2),
            PixelPass.Generated generated => ProceduralKernels.Generated(generated).Bind(work => Lower(generated, work)),
            PixelPass.Convolved convolved => Optical(convolved).Match(
                Some: optical => Scattered(optical).Bind(work => Lower(convolved, work)),
                None: () => Lower(convolved, Work.Transform(convolved.Input, convolved, static (scope, pass, source, destination) =>
                    scope.Image(pass.Spread).Bind(spread => Fourier.Convolved(scope, source, spread, pass, destination))))),
            PixelPass.Composited composited => Fault.Unless(composited.Masks.Count <= (int)Composited_limit.masks
                    && composited.Space is { White: > 0f and < float.PositiveInfinity } and (BlendingSpace.Display or BlendingSpace.Signal
                        or BlendingSpace.SceneLinear { Grey: > 0f and < float.PositiveInfinity } or BlendingSpace.Logarithmic { Grey: > 0f and < float.PositiveInfinity, Latitude: > 1f }),
                ImagingReason.Range, (composited.Masks.Count, composited.Space))
                .Bind(_ => Lower(composited, new Work.Layers(composited.Backdrop, [(PixelKernels.Composited(composited), composited.Layer)]))),
            PixelPass.Measured measured => Lower(measured, Statistics.Plan(measured)),
            PixelPass.Quantized owner => owner.Scheme switch {
                QuantizationScheme.Uniform uniform => Lower(owner, Uniform(owner.Input, uniform)),
                QuantizationScheme.Posterized posterized => Lower(owner, new Work.FusedChain(owner.Input, Straight(owner.Input, [QuantizationKernels.Posterized(posterized)]))),
                QuantizationScheme.Palette palette => Lower(owner, Work.Transform(owner.Input, (Palette: palette, Dither: QuantizationKernels.Palette(palette)),
                    static (scope, state, source, destination) => CoreImageRendering.Palettized(scope, state.Palette, state.Dither, source, destination))),
                QuantizationScheme.Jpeg { Generations: <= 0, Coded.IsNone: true } => Digest(owner.Input),
                QuantizationScheme.Jpeg { Generations: 1, Coded.IsNone: true, Encoding: Transfer.Linear } jpeg => Lower(owner, Jpeg(jpeg, owner.Input)),
                QuantizationScheme.Jpeg jpeg => Digest(Compressed(owner.Input, jpeg)),
            },
            PixelPass.Sorted { Order: SortOrder.Spans { Direction.Transposed: true } spans } sorted => Digest(spans.Pass(sorted.Input)),
            PixelPass.Sorted sorted => Lower(sorted, Work.Transform(sorted.Input, sorted.Order, Sorting.Sorted)),
            PixelPass.Denoised denoised => Lower(denoised, Work.Transform(denoised.Input, denoised, Denoiser.Denoised,
                retain: denoised.Filter is DenoiseFilter.Beauty or DenoiseFilter.Lightmap)),
            PixelPass.Upscaled upscaled => Lower(upscaled, Work.Transform(upscaled.Input, upscaled, Upscaling.Encode,
                static (pass, _) => pass.Extent, stable: upscaled.Method is UpscaleMethod.Spatial)),
            PixelPass.Kernel kernel => Lower(kernel, KernelPrograms.Kernel(kernel.Function, kernel.Arguments) with { Extent = Some(kernel.Extent) }),
        };

    private static Work Uniform(PixelPass input, QuantizationScheme.Uniform uniform) {
        KernelDispatch dispatch = QuantizationKernels.Uniform(uniform);
        return dispatch.Collective.IsSome ? new Work.Kernel(dispatch, [input]) : new Work.FusedChain(input, Straight(input, [dispatch]));
    }

    private Fin<UInt128> Sampled(PixelPass.Generated pass, Func<Matrix3x2, ProceduralField> field, int spacing = 1, double period = 1d) {
        PixelExtent extent = pass.Extent;
        int rate = extent.ShortSide / PixelExtent.Reference.ShortSide;
        int step = int.Min(rate * spacing, int.CreateSaturating(period * extent.ShortSide / 16d));
        return rate < 2 || step < 2
            ? ProceduralKernels.Generated(pass).Bind(work => Lower(pass, work))
            : PixelExtent.Validated(extent.Width / step, extent.Height / step).Bind(size => {
                Vector2 scale = extent.Point(Vector2.One) / size.Point(Vector2.One);
                return Digest(new PixelPass.Kernel(new PixelKernel(typeof(KernelDispatch).Assembly, "cubic_upsample", 16L), [new PixelPass.Generated(size, field(Matrix3x2.CreateScale(scale)))], extent));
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
