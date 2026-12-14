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
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
internal abstract partial record Work {
    public sealed record Frame : Work;
    public sealed record Guide(GuideRole Role) : Work;
    public sealed record Data(ImageSource Source) : Work;
    public sealed record Cached(IMTLTexture Texture) : Work;
    public sealed record FusedChain(PixelPass Source, Seq<KernelDispatch> Steps) : Work;
    public sealed record Kernel(KernelDispatch Dispatch, Seq<PixelPass> Textures = default, Seq<PixelTable> Tables = default, Option<PixelExtent> Extent = default) : Work {
        internal Option<(PixelExtent Extent, Option<(Seq<KernelDispatch> Into, Seq<KernelDispatch> Back)> Resampling)> Coded { get; init; }
    }
    public sealed record Filtered(PixelPass.Filtered Pass, Seq<PixelPass> Lights) : Work;
    public sealed record Measured(PixelPass Input, Measurement Measurement) : Work;
    public sealed record Convolved(PixelPass.Convolved Pass) : Work;
    public sealed record Speckled(ProceduralField.Spectral Field, PixelExtent Extent) : Work;
    public sealed record Veiled(ProceduralField.Spread Field, PointSpread.Veiling Function, PixelExtent Extent) : Work;
    public sealed record Diffracted(PointSpread.Diffraction Function, PixelExtent Extent) : Work;
    public sealed record Sorted(PixelPass.Sorted Pass) : Work;
    public sealed record Palettized(PixelPass Input, QuantizationScheme.Palette Palette, Option<KernelDispatch> Dither) : Work;
    public sealed record Glyphs(ProceduralField.Glyphs Field) : Work;
    public sealed record Denoised(PixelPass.Denoised Pass) : Work;
    public sealed record Upscaled(PixelPass.Upscaled Pass) : Work;
}

internal sealed record Node(UInt128 Digest, Work Work, Seq<UInt128> Inputs, int Readers, Option<Seq<UInt128>> Bound, Option<TextureKey> Key) {
    internal bool Constant => Bound.Exists(static bound => bound.IsEmpty);

    internal bool Retained => Work is Work.Denoised { Pass.Filter: DenoiseFilter.Beauty or DenoiseFilter.Lightmap };
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PassGraph(Func<ImageSource, Fin<UInt128>> content) {

    // --- [DIGESTS]

    private readonly Dictionary<PixelPass, UInt128> _digests = [with(ReferenceEqualityComparer.Instance)];
    private readonly OrderedDictionary<UInt128, Node> _lowered = [];

    internal Fin<UInt128> Digest(PixelPass pass)
        => _digests.TryGetValue(pass, out UInt128 known) ? known : Lowering(pass).Map(digest => _digests[pass] = digest);

    private Fin<UInt128> Lower(PixelPass pass, Work work)
        => HashWork(pass, work).Map(hashed => {
            UInt128 key = hashed.Digest.GetCurrentHashAsUInt128();
            Seq<UInt128> inputs = hashed.Edges.Distinct().Strict();
            _lowered.TryAdd(key, new Node(key, work, inputs, Readers: 0, Bound(key, work, inputs), Key: None));
            return key;
        });

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashWork(PixelPass self, Work work)
        => work.SwitchPartially(
            (Graph: this, Self: self, Content: content),
            @default: static (state, other) => new StructuralHash(state.Self, state.Graph.Digest, state.Content).Appended((new XxHash128(), []), other),
            fusedChain: static (state, chain) => state.Graph.HashChain(chain),
            kernel: static (state, kernel) => state.Graph.HashKernel(kernel));

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashChain(Work.FusedChain chain)
        => Digest(chain.Source).Bind(source => chain.Steps.FoldM((Digest: new XxHash128().Integer(1).Integer(source).Integer(chain.Steps.Count), Edges: Seq(source)), HashDispatch).As());

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashKernel(Work.Kernel kernel)
        => HashDispatch((new XxHash128().Integer(2).Integer(kernel.Textures.Count).Integer(kernel.Tables.Count), []), kernel.Dispatch)
            .Bind(dispatched => kernel.Textures.FoldM(dispatched, (held, pass) => Digest(pass).Map(edge => (held.Digest.Integer(edge), held.Edges.Add(edge)))).As())
            .Bind(held => {
                XxHash128 tabled = kernel.Tables.Fold(held.Digest, static (written, table) => written.Integer(TexturePool.Digest(table)));
                XxHash128 sized = kernel.Extent.Fold(tabled, static (written, extent) => written.Integer(extent.Width).Integer(extent.Height));
                return kernel.Coded.Bind(static coded => coded.Resampling).Match(
                    Some: steps => (steps.Into + steps.Back).FoldM((Digest: sized.Integer(steps.Into.Count).Integer(steps.Back.Count), held.Edges), HashDispatch).As(),
                    None: () => (sized, held.Edges));
            });

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> HashDispatch((XxHash128 Digest, Seq<UInt128> Edges) held, KernelDispatch dispatch)
        => dispatch.Parameters.Bindings.FoldM(
            (Digest: held.Digest.Integer(StructuralHash.Library(dispatch.Library)).Text(dispatch.Function).Bytes(dispatch.Parameters.Bytes.AsSpan())
                .Integer(dispatch.WorkUnits).Flag(dispatch.Wavefront.IsSome).Integer(dispatch.Wavefront.IfNone(0)).Integer(dispatch.Parameters.Bindings.Count), held.Edges),
            (written, binding) => binding.Source.Switch<(PassGraph Graph, XxHash128 Digest, Seq<UInt128> Edges), Fin<(XxHash128 Digest, Seq<UInt128> Edges)>>(
                (Graph: this, Digest: written.Digest.Integer(binding.Offset), written.Edges),
                pass: static (state, bound) => state.Graph.Digest(bound.Source).Map(edge => (state.Digest.Integer(0).Integer(edge), state.Edges.Add(edge))),
                texels: static (state, texels) => (state.Digest.Integer(1).Integer(TexturePool.Digest(texels)), state.Edges),
                lattice: static (state, lattice) => (state.Digest.Integer(2).Integer(TexturePool.Digest(lattice)), state.Edges),
                curve: static (state, curve) => (state.Digest.Integer(3).Integer(TexturePool.Digest(curve)), state.Edges))).As();

    // --- [CONTENT]

    internal Fin<Seq<Node>> Identified(PixelPass root)
        => Digest(root).Map(_ => toSeq(_lowered.Values).Filter(static node => node.Retained).Bind(static node => node.Bound.ToSeq().Flatten()).Distinct().Map(digest => _lowered[digest]).Strict());

    private Option<Seq<UInt128>> Bound(UInt128 digest, Work work, Seq<UInt128> inputs)
        => work.SwitchPartially(
            (Graph: this, Digest: digest, Inputs: inputs),
            @default: static (state, _) => state.Inputs.Traverse(input => state.Graph._lowered[input].Bound).As().Map(static bound => bound.Flatten().Distinct().Strict()),
            frame: static (state, _) => Some(Seq(state.Digest)),
            guide: static (state, _) => Some(Seq(state.Digest)),
            upscaled: static (state, upscaled) => upscaled.Pass.Method is UpscaleMethod.Spatial
                ? state.Inputs.Traverse(input => state.Graph._lowered[input].Bound).As().Map(static bound => bound.Flatten().Distinct().Strict())
                : None);

    private static Option<TextureKey> Key(Node node, HashMap<UInt128, UInt128> contents)
        => node.Bound.Filter(bound => bound.IsEmpty || node.Retained)
            .Bind(bound => bound.Traverse(digest => contents.Find(digest)).As())
            .Map(held => TextureKey.Pass(node.Digest) with { Content = held.IsEmpty ? default : held.Fold(new XxHash128(), static (digest, content) => digest.Integer(content)).GetCurrentHashAsUInt128() });

    // --- [SCHEDULE]

    internal Fin<Seq<Node>> Compiled(PixelPass root, HashMap<UInt128, UInt128> contents, Func<TextureKey, Option<IMTLTexture>> cached)
        => Digest(root).Map(top => {
            Seq<Node> lowered = toSeq(_lowered.Values);
            HashMap<UInt128, Node> kept = lowered.FoldBack((Readers: HashMap((top, Seq<UInt128>())), Kept: HashMap<UInt128, Node>()), (held, node) =>
                (from readers in held.Readers.Find(node.Digest)
                 let read = node with { Readers = readers.Count, Key = Key(node, contents) }
                 let placed = (read.Key.Bind(cached).Map(texture => read with { Work = new Work.Cached(texture), Inputs = [] }) || Fuse(read, readers, held.Kept)).IfNone(read)
                 select (
                     placed.Inputs.Fold(held.Readers, (reading, input) =>
                         reading.AddOrUpdate(input, found => found.Exists(reader => reader == placed.Digest) ? found : found.Add(placed.Digest), Seq(placed.Digest))),
                     held.Kept.AddOrUpdate(placed.Digest, placed))).IfNone(held)).Kept;
            return lowered.Choose(node => kept.Find(node.Digest)).Strict();
        });

    // --- [FUSION]

    private Option<Node> Fuse(Node inner, Seq<UInt128> readers, HashMap<UInt128, Node> kept)
        => (inner.Work, readers) is (Work.FusedChain before, [var single])
            ? kept.Find(single).Bind(outer => outer.Work is Work.FusedChain after && outer.Constant == inner.Constant && _digests.TryGetValue(after.Source, out UInt128 source) && source == inner.Digest
                && !after.Steps.Bind(static step => step.Parameters.Bindings).Exists(binding => binding.Source is TextureBinding.Pass held && _digests.TryGetValue(held.Source, out UInt128 used) && used == inner.Digest)
                    ? Some(outer with { Work = new Work.FusedChain(before.Source, Joined(before.Steps, after.Steps)), Inputs = (inner.Inputs + outer.Inputs.Filter(input => input != inner.Digest)).Distinct() })
                    : None)
            : None;

    private static Seq<KernelDispatch> Joined(Seq<KernelDispatch> inner, Seq<KernelDispatch> outer)
        => inner.Last == ShaderCalls.Premultiply && outer.Head == ShaderCalls.Unpremultiply ? inner.Init + outer.Tail : inner + outer;

    // --- [LOWERING]

    private static Seq<KernelDispatch> Straight(Seq<KernelDispatch> steps) => ShaderCalls.Unpremultiply.Cons(steps).Add(ShaderCalls.Premultiply);

    private static Seq<KernelDispatch> ColorSteps(ColorTransform transform, PixelPass input)
        => transform.Steps.Bind(step => ShaderCalls.Color(step, input)) switch { [] => [], var steps => Straight(steps) };

    private static PixelPass.Positional Unpremultiplied(PixelPass pass) => new(pass, new PositionalOperation.Unpremultiply());

    private static Measurement Compared(Measurement measurement) => measurement is Measurement.Comparison comparison ? new Measurement.Comparison(Unpremultiplied(comparison.Reference)) : measurement;

    private Fin<UInt128> Lowering(PixelPass pass)
        => pass.Switch(this,
            frame: static (graph, frame) => graph.Lower(frame, new Work.Frame()),
            guide: static (graph, guide) => graph.Lower(guide, new Work.Guide(guide.Role)),
            image: static (graph, image) => graph.Digest(new PixelPass.Positional(new PixelPass.Data(image.Source), new PositionalOperation.Premultiply())),
            data: static (graph, data) => graph.Lower(data, new Work.Data(data.Source)),
            point: static (graph, point) => ColorSteps(point.Transform, point.Input) switch { [] => graph.Digest(point.Input), var steps => graph.Lower(point, new Work.FusedChain(point.Input, steps)) },
            positional: static (graph, positional) => graph.Positioned(positional),
            filtered: static (graph, filtered) => graph.Lower(filtered, new Work.Filtered(filtered, ShaderCalls.Lights(filtered.Filter))),
            warped: static (graph, warped) => ShaderCalls.Warped(warped).Bind(dispatch => graph.Lower(warped, new Work.Kernel(dispatch, [warped.Input]))),
            generated: static (graph, generated) => ShaderCalls.Generated(generated).Bind(work => graph.Lower(generated, work)),
            convolved: static (graph, convolved) => graph.Lower(convolved, new Work.Convolved(convolved)),
            composited: static (graph, composited) => graph.Lower(composited, new Work.Kernel(ShaderCalls.Composited(composited), [composited.Backdrop, composited.Layer])),
            measured: static (graph, measured) => measured.Measurement is Measurement.Scope { Kind: Scope.Chromaticity { Signal.Transfer: not Transfer.Linear } chromaticity }
                ? graph.Digest(new PixelPass.Measured(
                    new PixelPass.Point(measured.Input, chromaticity.Signal.Transfer.Decode), new Measurement.Scope(chromaticity with { Signal = chromaticity.Signal with { Transfer = new Transfer.Linear() } })))
                : graph.Lower(measured, new Work.Measured(Unpremultiplied(measured.Input), Compared(measured.Measurement))),
            quantized: static (graph, owner) => owner.Scheme.Switch((Graph: graph, Owner: owner),
                uniform: static (state, uniform) => state.Graph.Lower(state.Owner, uniform.Method.Pattern.Match<Work>(
                    Left: _ => new Work.FusedChain(state.Owner.Input, Straight([ShaderCalls.Uniform(uniform)])),
                    Right: _ => new Work.Kernel(ShaderCalls.Uniform(uniform), [state.Owner.Input]))),
                posterized: static (state, posterized) => state.Graph.Lower(state.Owner, new Work.FusedChain(state.Owner.Input, Straight([ShaderCalls.Posterized(posterized)]))),
                palette: static (state, palette) => state.Graph.Lower(state.Owner, new Work.Palettized(state.Owner.Input, palette, ShaderCalls.Palette(palette))),
                jpeg: static (state, jpeg) => jpeg switch {
                    { Generations: <= 0, Coded.IsNone: true } => state.Graph.Digest(state.Owner.Input),
                    { Generations: > 0, Encoding: not Transfer.Linear } =>
                        state.Graph.Digest(new PixelPass.Point(new PixelPass.Quantized(new PixelPass.Point(state.Owner.Input, jpeg.Encoding.Encode), jpeg with { Encoding = new Transfer.Linear() }), jpeg.Encoding.Decode)),
                    _ => state.Graph.Lower(state.Owner, new Work.Kernel(
                        Parameters.Of(new Jpeg_parameters {
                            quality = jpeg.Codec.Quality, color = jpeg.Codec.Color.Code, generations = jpeg.Generations, has_coded = jpeg.Coded.IsSome.Flag,
                            width = (uint)jpeg.Coded.Map(static coded => coded.Width).IfNone(0), height = (uint)jpeg.Coded.Map(static coded => coded.Height).IfNone(0),
                        }).Called(ShaderCalls.Named(jpeg)) with { WorkUnits = 576L * long.Max(jpeg.Generations, 1) },
                        [state.Owner.Input]) {
                        Coded = jpeg.Coded.Map(coded => (coded, Some(jpeg.Encoding).Filter(_ => jpeg.Generations <= 0)
                            .Map(encoding => (ColorSteps(encoding.Encode, state.Owner.Input), ColorSteps(encoding.Decode, state.Owner.Input))))),
                    }),
                }),
            sorted: static (graph, sorted) => sorted.Order is SortOrder.Spans { Direction.Transposed: true } spans ? graph.Digest(spans.Pass(sorted.Input)) : graph.Lower(sorted, new Work.Sorted(sorted)),
            denoised: static (graph, denoised) => graph.Lower(denoised, new Work.Denoised(denoised)),
            upscaled: static (graph, upscaled) => graph.Lower(upscaled, new Work.Upscaled(upscaled)),
            kernel: static (graph, kernel) => graph.Lower(kernel, ShaderCalls.Kernel(kernel.Function, kernel.Arguments) with { Extent = Some(kernel.Extent) }));

    private Fin<UInt128> Positioned(PixelPass.Positional pass) {
        static Fin<UInt128> Dispatch((PassGraph Graph, PixelPass.Positional Pass) state)
            => ShaderCalls.Positional(state.Pass.Operation).Bind(step => state.Graph.Lower(state.Pass, new Work.FusedChain(state.Pass.Input, [step])));

        return pass.Operation.SwitchPartially((Graph: this, Pass: pass),
            @default: static (state, _) => Dispatch(state),
            unpremultiply: static (state, _) => state.Graph.Digest(state.Pass.Input).Bind(input =>
                state.Graph._lowered[input].Work is Work.FusedChain { Steps: [var only] } chain && only == ShaderCalls.Premultiply ? state.Graph.Digest(chain.Source) : Dispatch(state)),
            edgeSource: static (state, edge) => edge.Source is EdgeSource.Color ? state.Graph.Digest(state.Pass.Input) : Dispatch(state));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed record StructuralHash(PixelPass Self, Func<PixelPass, Fin<UInt128>> Pass, Func<ImageSource, Fin<UInt128>> Content) {
    private static readonly Func<Type, Shape> s_shapes = memoUnsafe<Type, Shape>(static type => new Shape(type));
    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> s_settled = [];

    internal static readonly Func<Assembly, UInt128> Library = memoUnsafe<Assembly, UInt128>(static library => new XxHash128().Text(library.GetName().FullName).GetCurrentHashAsUInt128());

    internal Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Appended((XxHash128 Digest, Seq<UInt128> Edges) held, object? value)
        => value is null
            ? (held.Digest.Integer((byte)0), held.Edges)
            : s_shapes(value.GetType()) switch { var shape => Typed(held.Digest.Integer(shape.Key), held.Edges, value, shape) };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Typed(XxHash128 digest, Seq<UInt128> edges, object value, Shape shape)
        => value switch {
            PixelPass pass when !ReferenceEquals(pass, Self) => Pass(pass).Map(edge => (digest.Integer(edge), edges.Add(edge))),
            PixelPass => Fields((digest, edges), value, shape),
            ImageSource source => Content(source).Map(identified => (digest.Integer(identified), edges)),
            Assembly library => (digest.Integer(Library(library)), edges),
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
            ReadOnlyMemory2D<float> grid => (Range(0, grid.Height).Fold(digest.Integer(grid.Height).Integer(grid.Width), (written, row) => written.Bytes(MemoryMarshal.AsBytes(grid.Span.GetRowSpan(row)))), edges),
            Delegate => Fault.Of(ImagingReason.Unsupported, value.GetType()),
            IConvertible<string> text => (digest.Text(text.ToValue()), edges),
            IConvertible<int> number => (digest.Integer(number.ToValue()), edges),
            IEnumerable items when shape.Unordered => Ordered((digest, edges), items),
            IEnumerable items when shape.Enumerated => toSeq(items.Cast<object?>()).Strict() switch { var listed => listed.FoldM((digest.Integer(listed.Count), edges), Appended).As() },
            ValueType => Fields((digest, edges), value, shape),
            _ when s_settled.TryGetValue(value, out StrongBox<UInt128>? settled) => (digest.Integer(settled.Value), edges),
            _ => Fields((new XxHash128(), []), value, shape).Map(hashed => hashed switch {
                (var own, []) => (digest.Integer(s_settled.GetOrAdd(value, static (_, hash) => new StrongBox<UInt128>(hash.GetCurrentHashAsUInt128()), own).Value), edges),
                var (own, read) => (digest.Integer(own.GetCurrentHashAsUInt128()), edges + read),
            }),
        };

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Fields((XxHash128 Digest, Seq<UInt128> Edges) held, object value, Shape shape)
        => shape.Fields.FoldM(held, (written, field) => Appended(written, field.GetValue(value))).As();

    private Fin<(XxHash128 Digest, Seq<UInt128> Edges)> Ordered((XxHash128 Digest, Seq<UInt128> Edges) held, IEnumerable items)
        => toSeq(items.Cast<object?>()).TraverseM(item => Appended((new XxHash128(), []), item)
                .Map(static read => (Digest: read.Digest.GetCurrentHashAsUInt128(), read.Edges))).As()
            .Map(entries => entries.OrderBy(static entry => entry.Digest)
                .Aggregate((Digest: held.Digest.Integer(entries.Count), held.Edges), static (written, entry) => (written.Digest.Integer(entry.Digest), written.Edges + entry.Edges)));

    private sealed class Shape(Type type) {
        internal UInt128 Key { get; } = new XxHash128().Text(type.AssemblyQualifiedName ?? type.Name).GetCurrentHashAsUInt128();
        internal Seq<FieldInfo> Fields { get; } = Hierarchy(type).Bind(static level =>
            toSeq(level.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly).OrderBy(static field => field.Name, StringComparer.Ordinal))).Strict();
        internal bool Unordered { get; } = type.IsGenericType && (type.GetGenericTypeDefinition() == typeof(HashMap<,>) || type.GetGenericTypeDefinition() == typeof(LanguageExt.HashSet<>));
        internal bool Enumerated { get; } = type.IsAssignableTo(typeof(IEnumerable)) && !(type.IsGenericType && type.GetGenericTypeDefinition() == typeof(ImmutableArray<>));

        private static Seq<Type> Hierarchy(Type type) => Optional(type.BaseType).Map(Hierarchy).IfNone(Seq<Type>()).Add(type);
    }
}
