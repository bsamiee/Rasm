using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO.Hashing;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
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
using TinyEXR;

namespace Rasm.Metal;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record Work {
    public closed record Supplied : Work;
    public sealed record Frame : Supplied;
    public sealed record Guide(GuideRole Role) : Supplied;
    public sealed record Data(ImageSource Source) : Work;
    public sealed record Cached(IMTLTexture Texture) : Work;
    public sealed record FusedChain(PixelPass Source, Seq<KernelDispatch> Steps) : Work;
    public sealed record Kernel(KernelDispatch Dispatch, Seq<PixelPass> Textures = default, Seq<PixelTable> Tables = default, Option<PixelExtent> Extent = default) : Work {
        internal Option<(PixelExtent Extent, Option<(Seq<KernelDispatch> Into, Seq<KernelDispatch> Back)> Resampling)> Coded { get; init; }
    }
    public sealed record Filtered(PixelPass.Filtered Pass, Seq<PixelPass> Lights) : Work;
    public sealed record Measured(PixelPass Input, Measurement Measurement) : Work;
    public sealed record Convolved(PixelPass.Convolved Pass) : Work;
    public sealed record Optical(PixelPass Input, PixelPass.Generated Spread, PixelExtent Size, WrapMode Border) : Work;
    public sealed record Speckled(ProceduralField.Spectral Field, PixelExtent Extent) : Work;
    public sealed record Veiled(ProceduralField.Spread Field, PointSpread.Veiling Function, PixelExtent Extent) : Work;
    public sealed record Diffracted(PointSpread.Diffraction Function, PixelExtent Extent) : Work;
    public sealed record Sorted(PixelPass.Sorted Pass) : Work;
    public sealed record Palettized(PixelPass Input, QuantizationScheme.Palette Palette, Option<KernelDispatch> Dither) : Work;
    public sealed record Glyphs(ProceduralField.Glyphs Field) : Work;
    public sealed record Denoised(PixelPass.Denoised Pass) : Work;
    public sealed record Upscaled(PixelPass.Upscaled Pass) : Work;
}

internal sealed record Node(
    UInt128 Digest, Work Work, Seq<UInt128> Inputs, int Readers, Option<Seq<UInt128>> Bound, Option<TextureKey> Key,
    Seq<TextureKey> Ancestors = default, HashMap<UInt128, UInt128> Stamps = default) {
    internal bool Constant => Bound.Exists(static bound => bound.IsEmpty);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PassGraph(Func<ImageSource, Fin<UInt128>> content, Option<FramePixels> supplied) {

    // --- [DIGESTS]

    private readonly Dictionary<PixelPass, UInt128> _digests = [with(ReferenceEqualityComparer.Instance)];
    private readonly OrderedDictionary<UInt128, Node> _lowered = [];
    private ImmutableHashSet<UInt128> _retained = [];

    private UInt128 Retain(UInt128 digest) {
        _retained = _retained.Add(digest);
        return digest;
    }

    internal Fin<UInt128> Digest(PixelPass pass)
        => _digests.TryGetValue(pass, out UInt128 known)
            ? known
            : Monad.recur(
                new Walk([(pass, false)], ImmutableHashSet.Create<PixelPass>(ReferenceEqualityComparer.Instance), []),
                walk => Fin.Succ(walk.Stack.IsEmpty ? Next.Done<Walk, Seq<PixelPass>>(walk.Order) : Next.Loop<Walk, Seq<PixelPass>>(Advanced(walk))))
                .As().Bind(order => order.FoldM(UInt128.Zero, (_, next) => Digested(next)).As());

    private Walk Advanced(Walk walk)
        => (walk.Stack[0], walk.Stack.Tail) switch {
            ((var held, true), var rest) => walk with { Stack = rest, Order = walk.Order.Add(held) },
            ((var held, false), var rest) when walk.Seen.Contains(held) || _digests.ContainsKey(held) => walk with { Stack = rest },
            ((var held, false), var rest) => walk with {
                Stack = Optical(held).Match(Some: static convolved => Seq(convolved.Input), None: () => StructuralHash.Inputs(held))
                    .Filter(input => !walk.Seen.Contains(input) && !_digests.ContainsKey(input)).Map(static input => (Pass: input, Expanded: false))
                    + (Pass: held, Expanded: true).Cons(rest),
                Seen = walk.Seen.Add(held),
            },
        };

    private Fin<UInt128> Digested(PixelPass pass) => _digests.TryGetValue(pass, out UInt128 known) ? known : Lowering(pass).Map(digest => _digests[pass] = digest);

    private sealed record Walk(Seq<(PixelPass Pass, bool Expanded)> Stack, ImmutableHashSet<PixelPass> Seen, Seq<PixelPass> Order);

    private Fin<UInt128> Lower(PixelPass pass, Work work)
        => HashWork(pass, work).Map(hashed => {
            UInt128 key = hashed.Digest.GetCurrentHashAsUInt128();
            Seq<UInt128> inputs = hashed.Edges.Distinct().Strict();
            _lowered.TryAdd(key, new Node(key, work, inputs, Readers: 0, work switch {
                Work.Supplied => Some(Seq(key)),
                Work.Upscaled { Pass.Method: not UpscaleMethod.Spatial } => None,
                Work.Data or Work.Cached or Work.FusedChain or Work.Kernel or Work.Filtered or Work.Measured or Work.Convolved or Work.Optical or Work.Speckled
                    or Work.Veiled or Work.Diffracted
                    or Work.Sorted or Work.Palettized or Work.Glyphs or Work.Denoised or Work.Upscaled =>
                    inputs.Traverse(input => _lowered[input].Bound).As().Map(static bound => bound.Flatten().Distinct().Strict()),
            }, Key: None));
            return work is Work.Denoised { Pass.Filter: DenoiseFilter.Beauty or DenoiseFilter.Lightmap } ? Retain(key) : key;
        });

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashWork(PixelPass self, Work work)
        => work switch {
            Work.FusedChain chain => Digest(chain.Source).Bind(source =>
                chain.Steps.FoldM((Digest: new XxHash128().Integer(1).Integer(source).Integer(chain.Steps.Count), Edges: Seq(source)), HashDispatch).As()),
            Work.Kernel kernel => HashDispatch((new XxHash128().Integer(2).Integer(kernel.Textures.Count).Integer(kernel.Tables.Count), []), kernel.Dispatch)
                .Bind(dispatched => kernel.Textures.FoldM(dispatched, HashPass).As())
                .Map(held => (Digest: kernel.Extent.Fold(
                    kernel.Tables.Fold(held.Digest, static (written, table) => written.Integer(TexturePool.Digest(table))),
                    static (written, extent) => written.Integer(extent.Width).Integer(extent.Height)), held.Edges))
                .Bind(sized => kernel.Coded.Bind(static coded => coded.Resampling).Match(
                    Some: steps => (steps.Into + steps.Back).FoldM((Digest: sized.Digest.Integer(steps.Into.Count).Integer(steps.Back.Count), sized.Edges), HashDispatch).As(),
                    None: () => sized)),
            Work.Supplied or Work.Data or Work.Cached or Work.Filtered or Work.Measured or Work.Convolved or Work.Optical or Work.Speckled or Work.Veiled
                or Work.Diffracted or Work.Sorted
                or Work.Palettized or Work.Glyphs or Work.Denoised or Work.Upscaled => new StructuralHash(self, Digest, content).Appended((new XxHash128(), []), work),
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashDispatch((XxHash128 Digest, Seq<UInt128> Edges) held, KernelDispatch dispatch)
        => dispatch.Parameters.Bindings.FoldM(
            (Digest: held.Digest.Integer(StructuralHash.s_library(dispatch.Library)).Text(dispatch.Function).Bytes(dispatch.Parameters.Bytes.AsSpan())
                .Integer(dispatch.WorkUnits).Integer(dispatch.SupportsRegions ? 1 : 0).Integer(dispatch.Block.Width).Integer(dispatch.Block.Height).Integer(dispatch.Parameters.Bindings.Count), held.Edges),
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

    internal Fin<Seq<(Node Node, bool Required)>> Identified(PixelPass root, Seq<PixelPass.Measured> readings = default)
        => Tops(root, readings).Map(_ => {
            LanguageExt.HashSet<UInt128> required = toHashSet(toSeq(_lowered.Values).Filter(node => _retained.Contains(node.Digest)).Bind(static node =>
                node.Bound.ToSeq().Flatten()));
            return toSeq(_lowered.Values).Filter(static node => node.Work is Work.Supplied).Map(node => (node, required.Contains(node.Digest))).Strict();
        });

    private Option<TextureKey> Key(Node node, HashMap<UInt128, UInt128> contents)
        => node.Work switch {
            Work.Supplied => None,
            Work.Data { Source: ImageSource.File file } => Some(new TextureKey(typeof(ImageSource.File), TexturePool.PathDigest(file), Content: node.Digest)),
            Work.Data or Work.Cached or Work.FusedChain or Work.Kernel or Work.Filtered or Work.Measured or Work.Convolved or Work.Optical or Work.Speckled
                or Work.Veiled or Work.Diffracted
                or Work.Sorted or Work.Palettized or Work.Glyphs or Work.Denoised or Work.Upscaled =>
                node.Bound.Filter(bound => bound.IsEmpty || _retained.Contains(node.Digest))
                    .Bind(bound => bound.Traverse(digest => contents.Find(digest)).As())
                    .Map(held => TextureKey.Pass(node.Digest) with {
                        Content = held.IsEmpty ? default : held.Fold(new XxHash128(), static (digest, content) => digest.Integer(content)).GetCurrentHashAsUInt128(),
                    }),
        };

    // --- [SCHEDULE]

    internal Fin<Seq<Node>> Compiled(PixelPass root, HashMap<UInt128, UInt128> contents, Func<TextureKey, Option<IMTLTexture>> cached, Seq<PixelPass.Measured> readings = default)
        => Tops(root, readings).Map(tops => {
            Seq<Node> lowered = toSeq(_lowered.Values);
            HashMap<UInt128, (Option<TextureKey> Key, Seq<TextureKey> Ancestors)> lineage = lowered.Fold(
                HashMap<UInt128, (Option<TextureKey> Key, Seq<TextureKey> Ancestors)>(),
                (held, node) => {
                    Option<TextureKey> key = Key(node, contents);
                    Seq<TextureKey> ancestors = node.Inputs.Bind(input => held.Find(input).Match(
                        Some: static prior => prior.Key.ToSeq() + prior.Ancestors,
                        None: static () => Seq<TextureKey>())).Distinct().Strict();
                    return held.Add(node.Digest, (key, ancestors));
                });
            HashMap<UInt128, Node> kept = lowered.FoldBack((Readers: toHashMap(tops.Map(static top => (top, Seq<UInt128>()))), Kept: HashMap<UInt128, Node>()), (held, node) =>
                (from readers in held.Readers.Find(node.Digest)
                 let entry = lineage[node.Digest]
                 let stamps = node.Bound.Map(bound => toHashMap(bound.Choose(digest => contents.Find(digest).Map(value => (digest, value))))).IfNone(HashMap<UInt128, UInt128>())
                 let read = node with { Readers = readers.Count, Key = entry.Key, Ancestors = entry.Ancestors, Stamps = stamps }
                 let placed = (read.Key.Bind(cached).Map(texture => read with { Work = new Work.Cached(texture), Inputs = [] }) || Fuse(read, readers, held.Kept)).IfNone(read)
                 select (
                     placed.Inputs.Filter(input => !tops.Exists(top => top == input)).Fold(held.Readers, (reading, input) =>
                         reading.AddOrUpdate(input, found => found.Exists(reader => reader == placed.Digest) ? found : found.Add(placed.Digest), Seq(placed.Digest))),
                     held.Kept.AddOrUpdate(placed.Digest, placed))).IfNone(held)).Kept;
            return lowered.Choose(node => kept.Find(node.Digest)).Strict();
        });

    private Fin<Seq<UInt128>> Tops(PixelPass root, Seq<PixelPass.Measured> readings)
        => root.Cons(readings.Map<PixelPass>(static reading => reading)).Traverse(Digest).As().Map(static tops => tops.Distinct().Strict());

    // --- [FUSION]

    private Option<Node> Fuse(Node inner, Seq<UInt128> readers, HashMap<UInt128, Node> kept)
        => !_retained.Contains(inner.Digest) && (inner.Work, readers) is (Work.FusedChain before, [var single])
            ? kept.Find(single).Bind(outer => outer.Work is Work.FusedChain after && outer.Constant == inner.Constant && _digests.TryGetValue(after.Source,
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
        => inner.Last == ShaderCalls.Premultiply && outer.Head == ShaderCalls.Unpremultiply ? inner.Init + outer.Tail : inner + outer;

    // --- [LOWERING]

    private static Seq<KernelDispatch> Straight(Seq<KernelDispatch> steps) => ShaderCalls.Unpremultiply.Cons(steps).Add(ShaderCalls.Premultiply);

    private static Seq<KernelDispatch> ColorSteps(ColorTransform transform, PixelPass input)
        => transform.Steps.Bind(step => ShaderCalls.Color(step, input)) switch { [] => [], var steps => Straight(steps) };

    private static Work.Kernel Jpeg(QuantizationScheme.Jpeg jpeg, PixelPass input, Option<(Seq<KernelDispatch> Into, Seq<KernelDispatch> Back)> resampling)
        => new(
            Parameters.Of(new Jpeg_parameters {
                quality = jpeg.Codec.Quality, color = jpeg.Codec.Color.Code, generations = jpeg.Generations, has_coded = jpeg.Coded.IsSome.Flag,
                width = (uint)jpeg.Coded.Map(static coded => coded.Width).IfNone(0), height = (uint)jpeg.Coded.Map(static coded => coded.Height).IfNone(0),
            }).Called(ShaderCalls.Named(jpeg)) with { WorkUnits = 576L * long.Max(jpeg.Generations, 1) },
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
            PixelPass.Frame frame => Lower(frame, supplied.Bind(static held => held.Frame).Map<Work>(static pixels =>
                new Work.Data(new ImageSource.Frame(pixels))).IfNone(static () => new Work.Frame())),
            PixelPass.Guide guide => Lower(
                guide, supplied.Bind(held => held.Guides.Find(guide.Role)).Map<Work>(static pixels => new Work.Data(new ImageSource.Frame(pixels))).IfNone(() =>
                    new Work.Guide(guide.Role))),
            PixelPass.Image image => Lower(image, new Work.Data(image.Source)),
            PixelPass.Point point => ColorSteps(point.Transform, point.Input) switch {
                [] => Digest(point.Input),
                var steps => Lower(point, new Work.FusedChain(point.Input, steps)),
            },
            PixelPass.Positional positional => positional.Operation switch {
                PositionalOperation.Unpremultiply when positional.Input is PixelPass.Positional { Operation: PositionalOperation.Premultiply } paired => Digest(paired.Input),
                PositionalOperation.EdgeSource { Source: EdgeSource.Color } => Digest(positional.Input),
                PositionalOperation.Difference or PositionalOperation.Contours or PositionalOperation.Isolation or PositionalOperation.Pull or PositionalOperation.Matte
                    or PositionalOperation.WorldPosition or PositionalOperation.PhotonNoise or PositionalOperation.Grain or PositionalOperation.BrightPass
                    or PositionalOperation.DamageMarks or PositionalOperation.FlickerGain or PositionalOperation.VideoNoise or PositionalOperation.Raster
                        or PositionalOperation.Snow or PositionalOperation.CrossColor or PositionalOperation.Channels or PositionalOperation.Opaque
                    or PositionalOperation.Unpremultiply or PositionalOperation.Premultiply or PositionalOperation.EdgeSource or PositionalOperation.BokehDepth
                        or PositionalOperation.Reciprocal =>
                    ShaderCalls.Positional(positional.Operation, positional.Input).Bind(step => Lower(positional, new Work.FusedChain(positional.Input, [step]))),
            },
            PixelPass.Filtered filtered => Lower(filtered, new Work.Filtered(filtered, ShaderCalls.Lights(filtered.Filter))),
            PixelPass.Warped warped => ShaderCalls.Warped(warped).Bind(dispatch => Lower(warped, new Work.Kernel(dispatch, [warped.Input]))),
            PixelPass.Generated { Field: ProceduralField.NoiseLayer layer } generated when layer.Source.Basis is not NoiseBasis.White =>
                Sampled(generated, frame => layer with { Frame = frame * layer.Frame },
                    layer.Flame.IsSome ? 3 : layer.Leaks.IsSome || layer.Source.Basis is NoiseBasis.Voronoi ? 2 : 1,
                    double.Min(double.Abs(layer.Source.ScaleX), double.Abs(layer.Source.ScaleY))),
            PixelPass.Generated { Field: ProceduralField.Starfield stars } generated => Sampled(generated, frame => stars with { Frame = frame * stars.Frame }, 2),
            PixelPass.Generated { Field: ProceduralField.Bolt bolt } generated => Sampled(generated, frame => bolt with { Frame = frame * bolt.Frame }),
            PixelPass.Generated { Field: ProceduralField.Surface { Glass: GlassSurface.Raindrops } drops } generated => Sampled(generated, _ => drops, 3),
            PixelPass.Generated { Field: ProceduralField.Particles motes } generated =>
                Sampled(generated, _ => motes, motes.Shutter > 0d ? 3 : 2),
            PixelPass.Generated generated => ShaderCalls.Generated(generated).Bind(work => Lower(generated, work)),
            PixelPass.Convolved convolved => Optical(convolved).Match(
                Some: optical => Scattered(optical).Bind(work => Lower(convolved, work)),
                None: () => Lower(convolved, new Work.Convolved(convolved))),
            PixelPass.Composited composited => Lower(composited, new Work.Kernel(ShaderCalls.Composited(composited), [composited.Backdrop, composited.Layer])),
            PixelPass.Measured { Measurement: Measurement.Scope { Kind: Scope.Chromaticity { Signal.Transfer: not Transfer.Linear } chromaticity } } measured =>
                Digest(new PixelPass.Measured(
                new PixelPass.Point(measured.Input, chromaticity.Signal.Transfer.Decode), new Measurement.Scope(chromaticity with {
                    Signal = chromaticity.Signal with { Transfer = new Transfer.Linear() },
                }))),
            PixelPass.Measured { Measurement: Measurement.Tones or Measurement.Clipping } measured => Lower(measured, new Work.Measured(measured.Input, measured.Measurement)),
            PixelPass.Measured measured => Lower(measured, new Work.Measured(Unpremultiplied(measured.Input), Compared(measured.Measurement))),
            PixelPass.Quantized owner => owner.Scheme switch {
                QuantizationScheme.Uniform uniform => Lower(owner, uniform.Method.Pattern.Match<Work>(
                    Left: _ => new Work.FusedChain(owner.Input, Straight([ShaderCalls.Uniform(uniform)])),
                    Right: _ => new Work.Kernel(ShaderCalls.Uniform(uniform), [owner.Input]))),
                QuantizationScheme.Posterized posterized => Lower(owner, new Work.FusedChain(owner.Input, Straight([ShaderCalls.Posterized(posterized)]))),
                QuantizationScheme.Palette palette => Lower(owner, new Work.Palettized(owner.Input, palette, ShaderCalls.Palette(palette))),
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
            PixelPass.Sorted sorted => Lower(sorted, new Work.Sorted(sorted)),
            PixelPass.Denoised denoised => Lower(denoised, new Work.Denoised(denoised)),
            PixelPass.Upscaled upscaled => Lower(upscaled, new Work.Upscaled(upscaled)),
            PixelPass.Kernel kernel => Lower(kernel, ShaderCalls.Kernel(kernel.Function, kernel.Arguments) with { Extent = Some(kernel.Extent) }),
        };

    private Fin<UInt128> Sampled(PixelPass.Generated pass, Func<Matrix3x2, ProceduralField> field, int spacing = 1, double period = 1d) {
        PixelExtent extent = pass.Extent;
        int rate = extent.ShortSide / PixelExtent.Reference.ShortSide;
        int step = int.Min(rate * spacing, int.CreateSaturating(period * extent.ShortSide / 16d));
        return rate < 2 || step < 2
            ? ShaderCalls.Generated(pass).Bind(work => Lower(pass, work))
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

    private static Fin<Work.Optical> Scattered((PixelPass Input, PixelExtent Frame, PointSpread Function, WrapMode Border) optical) {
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
               select new Work.Optical(optical.Input, new PixelPass.Generated(kernel, new ProceduralField.Spread(spread)), size, optical.Border);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed record StructuralHash(PixelPass Self, Func<PixelPass, Fin<UInt128>> Pass, Func<ImageSource, Fin<UInt128>> Content) {
    private static readonly Func<Type, Shape> s_shapes = memoUnsafe<Type, Shape>(static type => new Shape(type));
    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> s_settled = [];

    internal static readonly Func<Assembly, UInt128> s_library = memoUnsafe<Assembly, UInt128>(static library => new XxHash128().Text(library.GetName().FullName)
        .GetCurrentHashAsUInt128());

    internal static Seq<PixelPass> Inputs(PixelPass self) => Within(self, self, s_shapes(self.GetType()));

    private static Seq<PixelPass> Read(PixelPass self, object? value)
        => value switch {
            null => [],
            PixelPass pass when !ReferenceEquals(pass, self) => [pass],
            ImageSource or Assembly or string or Delegate or Enum or ReadOnlyMemory<byte> or ReadOnlyMemory2D<float> or IConvertible<string> or IConvertible<int> => [],
            _ when s_settled.TryGetValue(value, out _) => [],
            _ => s_shapes(value.GetType()) switch { { Referenceless: true } or { Plain: true } => [], { Unordered: true } or { Enumerated: true } =>
                toSeq(((IEnumerable)value).Cast<object?>()).Bind(item => Read(self, item)),
                var shape => Within(self, value, shape),
            },
        };

    private static Seq<PixelPass> Within(PixelPass self, object value, Shape shape) => shape.Fields.Bind(field => Read(self, field.GetValue(value)));

    internal Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Appended((XxHash128 Digest, Seq<UInt128> Edges) held, object? value)
        => value is null
            ? (held.Digest.Integer((byte)0), held.Edges)
            : Typed(held, value, s_shapes(value.GetType()));

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Typed((XxHash128 Digest, Seq<UInt128> Edges) held, object value, Shape shape) {
        (XxHash128 digest, Seq<UInt128> edges) = (held.Digest.Integer(shape.Key), held.Edges);
        return value switch {
            PixelPass pass when !ReferenceEquals(pass, Self) => Pass(pass).Map(edge => (digest.Integer(edge), edges.Add(edge))),
            PixelPass => Fields((digest, edges), value, shape),
            ImageSource source => Content(source).Map(identified => (digest.Integer(identified), edges)),
            Assembly library => (digest.Integer(s_library(library)), edges),
            string text => (digest.Text(text), edges),
            nint number => (digest.Integer((long)number), edges),
            nuint number => (digest.Integer((ulong)number), edges),
            ulong or Enum when Type.GetTypeCode(value.GetType()) is TypeCode.UInt64 => (digest.Integer(Convert.ToUInt64(value, CultureInfo.InvariantCulture)), edges),
            bool or byte or sbyte or short or ushort or char or int or uint or long or Enum => (digest.Integer(Convert.ToInt64(value, CultureInfo.InvariantCulture)), edges),
            Half number => (digest.Integer(BitConverter.HalfToUInt16Bits(number)), edges),
            float number => (digest.Integer(BitConverter.SingleToUInt32Bits(number)), edges),
            double number => (digest.Integer(BitConverter.DoubleToUInt64Bits(number)), edges),
            byte[] bytes => (digest.Bytes(bytes), edges),
            int[] numbers => (digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan())), edges),
            float[] numbers => (digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan())), edges),
            double[] numbers => (digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan())), edges),
            Vector4[] numbers => (digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan())), edges),
            ReadOnlyMemory<byte> bytes => (digest.Bytes(bytes.Span), edges),
            ReadOnlyMemory2D<float> grid => (Range(0, grid.Height).Fold(digest.Integer(grid.Height).Integer(grid.Width), (written, row) =>
                written.Bytes(MemoryMarshal.AsBytes(grid.Span.GetRowSpan(row)))), edges),
            Delegate => Fault.Of(ImagingReason.Unsupported, value.GetType()),
            IConvertible<string> text => (digest.Text(text.ToValue()), edges),
            IConvertible<int> number => (digest.Integer(number.ToValue()), edges),
            IEnumerable items when shape.Unordered => Ordered((digest, edges), items),
            IEnumerable items when shape.Enumerated => Listed((digest, edges), toSeq(items.Cast<object?>()).Strict()),
            ValueType => Fields((digest, edges), value, shape),
            _ when s_settled.TryGetValue(value, out StrongBox<UInt128>? settled) => (digest.Integer(settled.Value), edges),
            _ => Fields((new XxHash128(), []), value, shape).Map(hashed => hashed switch {
                (var own, []) => (digest.Integer(s_settled.GetOrAdd(value, static (_, hash) => new StrongBox<UInt128>(hash.GetCurrentHashAsUInt128()), own).Value), edges),
                var (own, read) => (digest.Integer(own.GetCurrentHashAsUInt128()), edges + read),
            }),
        };
    }

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Listed((XxHash128 Digest, Seq<UInt128> Edges) held, Seq<object?> items)
        => items.FoldM((held.Digest.Integer(items.Count), held.Edges), Appended).As();

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Fields((XxHash128 Digest, Seq<UInt128> Edges) held, object value, Shape shape)
        => shape.Fields.FoldM(held, (written, field) => Appended(written, field.GetValue(value))).As();

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Ordered((XxHash128 Digest, Seq<UInt128> Edges) held, IEnumerable items)
        => toSeq(items.Cast<object?>()).TraverseM(item => Appended((new XxHash128(), []), item)
                .Map(static read => (Digest: read.Digest.GetCurrentHashAsUInt128(), read.Edges))).As()
            .Map(entries => entries.OrderBy(static entry => entry.Digest)
                .Aggregate((Digest: held.Digest.Integer(entries.Count), held.Edges), static (written, entry) => (written.Digest.Integer(entry.Digest),
                    written.Edges + entry.Edges)));

    private sealed class Shape(Type type) {
        internal UInt128 Key { get; } = new XxHash128().Text(type.AssemblyQualifiedName ?? type.Name).GetCurrentHashAsUInt128();
        internal Seq<FieldInfo> Fields { get; } = Hierarchy(type).Bind(static level =>
            toSeq(level.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly).OrderBy(static field =>
                field.Name, StringComparer.Ordinal))).Strict();
        internal bool Unordered { get; } = type.IsGenericType && (type.GetGenericTypeDefinition() == typeof(HashMap<,>)
            || type.GetGenericTypeDefinition() == typeof(LanguageExt.HashSet<>));
        internal bool Enumerated { get; } = type.IsAssignableTo(typeof(IEnumerable)) && !(type.IsGenericType && type.GetGenericTypeDefinition() == typeof(ImmutableArray<>));
        internal bool Referenceless { get; } = Unreferenced(type);
        internal bool Plain { get; } = Element(type) is { } element && Unreferenced(element);

        private static bool Unreferenced(Type type)
            => type.IsPrimitive || type.IsEnum || type.IsPointer
                || (type.IsValueType && type.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic).All(static field => Unreferenced(field.FieldType)));

        private static Type? Element(Type type)
            => type.IsArray
                ? type.GetElementType()
                : type.GetInterfaces().Prepend(type).FirstOrDefault(static face => face.IsGenericType
                    && face.GetGenericTypeDefinition() == typeof(IEnumerable<>))?.GetGenericArguments()[0];

        private static Seq<Type> Hierarchy(Type type) => Optional(type.BaseType).Map(Hierarchy).IfNone(Seq<Type>()).Add(type);
    }
}
