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
    public sealed record Spectrum(PixelPass.Generated Pass) : Work;
    public sealed record Sorted(PixelPass.Sorted Pass) : Work;
    public sealed record Palettized(PixelPass Input, QuantizationScheme.Palette Palette, Option<KernelDispatch> Dither) : Work;
    public sealed record Glyphs(ProceduralField.Glyphs Field, PixelExtent Extent) : Work;
    public sealed record Denoised(PixelPass.Denoised Pass) : Work;
    public sealed record Upscaled(PixelPass.Upscaled Pass) : Work;
}

internal sealed record Node(UInt128 Digest, Work Work, Seq<UInt128> Inputs, int Readers, Option<Seq<UInt128>> Bound, Option<TextureKey> Key) {
    internal bool Constant => Bound.Exists(static bound => bound.IsEmpty);

    internal bool Retained => Work is Work.Denoised { Pass.Filter: DenoiseFilter.Beauty or DenoiseFilter.Lightmap };
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PassGraph(Func<ImageSource, UInt128> content) {

    // --- [DIGESTS]

    private readonly Dictionary<PixelPass, UInt128> _digests = [];
    private readonly OrderedDictionary<UInt128, Node> _lowered = [];

    internal UInt128 Digest(PixelPass pass) =>
        _digests.TryGetValue(pass, out UInt128 known) ? known : _digests[pass] = Lowering(pass).Match(Left: Digest, Right: work => Lower(pass, work));

    private UInt128 Lower(PixelPass pass, Work work) {
        (XxHash128 digest, Seq<UInt128> edges) = HashWork(pass, work);
        UInt128 key = digest.GetCurrentHashAsUInt128();
        Seq<UInt128> inputs = edges.Distinct().Strict();
        _lowered.TryAdd(key, new Node(key, work, inputs, Readers: 0, Bound(key, work, inputs), Key: None));
        return key;
    }

    private (XxHash128 Digest, Seq<UInt128> Edges) HashWork(PixelPass self, Work work) =>
        work.SwitchPartially(
            (Graph: this, Self: self, Content: content),
            @default: static (state, other) => new StructuralHash(state.Self, state.Graph.Digest, state.Content).Appended((new XxHash128(), []), other),
            fusedChain: static (state, chain) => state.Graph.HashChain(chain),
            kernel: static (state, kernel) => state.Graph.HashKernel(kernel));

    private (XxHash128 Digest, Seq<UInt128> Edges) HashChain(Work.FusedChain chain) =>
        Digest(chain.Source) switch {
            var source => chain.Steps.Fold((Digest: new XxHash128().Integer(1).Integer(source).Integer(chain.Steps.Count), Edges: Seq(source)), HashDispatch),
        };

    private (XxHash128 Digest, Seq<UInt128> Edges) HashKernel(Work.Kernel kernel) {
        (XxHash128 digest, Seq<UInt128> edges) = kernel.Textures.Fold(
            HashDispatch((new XxHash128().Integer(2).Integer(kernel.Textures.Count).Integer(kernel.Tables.Count), []), kernel.Dispatch),
            (held, pass) => Digest(pass) switch { var edge => (held.Digest.Integer(edge), held.Edges.Add(edge)) });
        XxHash128 tabled = kernel.Tables.Fold(digest, static (written, table) => written.Integer(TexturePool.Digest(table)));
        return kernel.Coded.Bind(static coded => coded.Resampling).Fold(
            (Digest: kernel.Extent.Fold(tabled, static (written, extent) => written.Integer(extent.Width).Integer(extent.Height)), Edges: edges),
            (held, steps) => (steps.Into + steps.Back).Fold((held.Digest.Integer(steps.Into.Count).Integer(steps.Back.Count), held.Edges), HashDispatch));
    }

    private (XxHash128 Digest, Seq<UInt128> Edges) HashDispatch((XxHash128 Digest, Seq<UInt128> Edges) held, KernelDispatch dispatch) =>
        dispatch.Parameters.Bindings.Fold(
            (Digest: held.Digest.Text(dispatch.Library.GetName().FullName).Text(dispatch.Function).Bytes(dispatch.Parameters.Bytes.AsSpan())
                .Integer(dispatch.WorkUnits).Flag(dispatch.Wavefront.IsSome).Integer(dispatch.Wavefront.IfNone(0)).Integer(dispatch.Parameters.Bindings.Count), held.Edges),
            (written, binding) => binding.Source.Switch(
                (Graph: this, Digest: written.Digest.Integer(binding.Offset), written.Edges),
                pass: static (state, bound) => state.Graph.Digest(bound.Source) switch { var edge => (state.Digest.Integer(0).Integer(edge), state.Edges.Add(edge)) },
                texels: static (state, texels) => (state.Digest.Integer(1).Integer(TexturePool.Digest(texels)), state.Edges),
                lattice: static (state, lattice) => (state.Digest.Integer(2).Integer(TexturePool.Digest(lattice)), state.Edges),
                curve: static (state, curve) => (state.Digest.Integer(3).Integer(TexturePool.Digest(curve)), state.Edges)));

    // --- [CONTENT]

    internal Seq<Node> Identified(PixelPass root) {
        Digest(root);
        return toSeq(_lowered.Values).Filter(static node => node.Retained).Bind(static node => node.Bound.ToSeq().Flatten()).Distinct().Map(digest => _lowered[digest]).Strict();
    }

    private Option<Seq<UInt128>> Bound(UInt128 digest, Work work, Seq<UInt128> inputs) =>
        work.SwitchPartially(
            (Graph: this, Digest: digest, Inputs: inputs),
            @default: static (state, _) => state.Inputs.Traverse(input => state.Graph._lowered[input].Bound).As().Map(static bound => bound.Flatten().Distinct().Strict()),
            frame: static (state, _) => Some(Seq(state.Digest)),
            guide: static (state, _) => Some(Seq(state.Digest)),
            upscaled: static (state, upscaled) => upscaled.Pass.Method is UpscaleMethod.Spatial
                ? state.Inputs.Traverse(input => state.Graph._lowered[input].Bound).As().Map(static bound => bound.Flatten().Distinct().Strict())
                : None);

    private static Option<TextureKey> Key(Node node, HashMap<UInt128, UInt128> contents) =>
        node.Bound.Filter(bound => bound.IsEmpty || node.Retained)
            .Bind(bound => bound.Traverse(digest => contents.Find(digest)).As())
            .Map(held => TextureKey.Pass(node.Digest) with { Content = held.IsEmpty ? default : held.Fold(new XxHash128(), static (digest, content) => digest.Integer(content)).GetCurrentHashAsUInt128() });

    // --- [SCHEDULE]

    internal Seq<Node> Compiled(PixelPass root, HashMap<UInt128, UInt128> contents, Func<TextureKey, Option<IMTLTexture>> cached) {
        UInt128 top = Digest(root);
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
    }

    // --- [FUSION]

    private Option<Node> Fuse(Node inner, Seq<UInt128> readers, HashMap<UInt128, Node> kept) =>
        (inner.Work, readers) is (Work.FusedChain before, [var single])
        && kept[single] is { Work: Work.FusedChain after } outer
        && outer.Constant == inner.Constant
        && Digest(after.Source) == inner.Digest
        && !after.Steps.Bind(static step => step.Parameters.Bindings).Exists(binding => binding.Source is TextureBinding.Pass held && Digest(held.Source) == inner.Digest)
            ? Some(outer with { Work = new Work.FusedChain(before.Source, Joined(before.Steps, after.Steps)), Inputs = (inner.Inputs + outer.Inputs.Filter(input => input != inner.Digest)).Distinct() })
            : None;

    private static Seq<KernelDispatch> Joined(Seq<KernelDispatch> inner, Seq<KernelDispatch> outer) =>
        inner.Last == ShaderCalls.Premultiply && outer.Head == ShaderCalls.Unpremultiply ? inner.Init + outer.Tail : inner + outer;

    // --- [LOWERING]

    private static Seq<KernelDispatch> Straight(Seq<KernelDispatch> steps) => ShaderCalls.Unpremultiply.Cons(steps).Add(ShaderCalls.Premultiply);

    private static Seq<KernelDispatch> ColorSteps(ColorTransform transform, PixelPass input) =>
        transform.Steps.Bind(step => ShaderCalls.Color(step, input)) switch { [] => [], var steps => Straight(steps) };

    private static PixelPass.Positional Unpremultiplied(PixelPass pass) => new(pass, new PositionalOperation.Unpremultiply());

    private static Measurement Compared(Measurement measurement) => measurement is Measurement.Comparison comparison ? new Measurement.Comparison(Unpremultiplied(comparison.Reference)) : measurement;

    private Either<PixelPass, Work> Lowering(PixelPass pass) =>
        pass.Switch<PassGraph, Either<PixelPass, Work>>(this,
            frame: static (_, _) => new Work.Frame(),
            guide: static (_, guide) => new Work.Guide(guide.Role),
            image: static (_, image) => new PixelPass.Positional(new PixelPass.Data(image.Source), new PositionalOperation.Premultiply()),
            data: static (_, data) => new Work.Data(data.Source),
            point: static (_, point) => ColorSteps(point.Transform, point.Input) switch { [] => point.Input, var steps => new Work.FusedChain(point.Input, steps) },
            positional: static (graph, positional) => positional.Operation.SwitchPartially<(PassGraph Graph, PixelPass.Positional Positional), Either<PixelPass, Work>>(
                (graph, positional),
                @default: static (state, operation) => new Work.FusedChain(state.Positional.Input, [ShaderCalls.Positional(operation)]),
                unpremultiply: static (state, unpremultiply) =>
                    state.Graph._lowered[state.Graph.Digest(state.Positional.Input)].Work is Work.FusedChain { Steps: [var only] } chain && only == ShaderCalls.Premultiply
                        ? chain.Source
                        : new Work.FusedChain(state.Positional.Input, [ShaderCalls.Positional(unpremultiply)]),
                edgeSource: static (state, edgeSource) => edgeSource.Source is EdgeSource.Color
                    ? state.Positional.Input
                    : new Work.FusedChain(state.Positional.Input, [ShaderCalls.Positional(edgeSource)])),
            filtered: static (_, filtered) => new Work.Filtered(filtered, ShaderCalls.Lights(filtered.Filter)),
            warped: static (_, warped) => new Work.Kernel(ShaderCalls.Warped(warped), [warped.Input]),
            generated: static (_, generated) => ShaderCalls.Generated(generated).Match<Work>(
                Some: kernel => kernel with { Extent = Some(generated.Extent) },
                None: () => generated.Field is ProceduralField.Glyphs glyphs ? new Work.Glyphs(glyphs, generated.Extent) : new Work.Spectrum(generated)),
            convolved: static (_, convolved) => new Work.Convolved(convolved),
            composited: static (_, composited) => new Work.Kernel(ShaderCalls.Composited(composited), [composited.Backdrop, composited.Layer]),
            measured: static (_, measured) => measured.Measurement is Measurement.Scope { Kind: Scope.Chromaticity { Signal.Transfer: not Transfer.Linear } chromaticity }
                ? new PixelPass.Measured(
                    new PixelPass.Point(measured.Input, chromaticity.Signal.Transfer.Decode), new Measurement.Scope(chromaticity with { Signal = chromaticity.Signal with { Transfer = new Transfer.Linear() } }))
                : new Work.Measured(Unpremultiplied(measured.Input), Compared(measured.Measurement)),
            quantized: static (_, quantized) => quantized.Scheme.Switch<PixelPass.Quantized, Either<PixelPass, Work>>(quantized,
                uniform: static (owner, uniform) => uniform.Method.Pattern.Match<Work>(
                    Left: _ => new Work.FusedChain(owner.Input, Straight([ShaderCalls.Uniform(uniform)])),
                    Right: _ => new Work.Kernel(ShaderCalls.Uniform(uniform), [owner.Input])),
                posterized: static (owner, posterized) => new Work.FusedChain(owner.Input, Straight([ShaderCalls.Posterized(posterized)])),
                palette: static (owner, palette) => new Work.Palettized(owner.Input, palette, ShaderCalls.Palette(palette)),
                jpeg: static (owner, jpeg) => jpeg switch {
                    { Generations: <= 0, Coded.IsNone: true } => owner.Input,
                    { Generations: > 0, Encoding: not Transfer.Linear } =>
                        new PixelPass.Point(new PixelPass.Quantized(new PixelPass.Point(owner.Input, jpeg.Encoding.Encode), jpeg with { Encoding = new Transfer.Linear() }), jpeg.Encoding.Decode),
                    _ => new Work.Kernel(
                        Parameters.Of(new Jpeg_parameters {
                            quality = jpeg.Codec.Quality, color = jpeg.Codec.Color.Code, generations = jpeg.Generations, has_coded = jpeg.Coded.IsSome.Flag,
                            width = (uint)jpeg.Coded.Map(static coded => coded.Width).IfNone(0), height = (uint)jpeg.Coded.Map(static coded => coded.Height).IfNone(0),
                        }).Called(ShaderCalls.Named(jpeg)) with { WorkUnits = 576L * long.Max(jpeg.Generations, 1) },
                        [owner.Input]) {
                        Coded = jpeg.Coded.Map(coded => (coded, Some(jpeg.Encoding).Filter(_ => jpeg.Generations <= 0)
                            .Map(encoding => (ColorSteps(encoding.Encode, owner.Input), ColorSteps(encoding.Decode, owner.Input))))),
                    },
                }),
            sorted: static (_, sorted) => sorted.Order is SortOrder.Spans { Direction.Transposed: true } spans ? spans.Pass(sorted.Input) : new Work.Sorted(sorted),
            denoised: static (_, denoised) => new Work.Denoised(denoised),
            upscaled: static (_, upscaled) => new Work.Upscaled(upscaled),
            kernel: static (_, kernel) => ShaderCalls.Kernel(kernel.Function, kernel.Arguments) with { Extent = Some(kernel.Extent) });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed record StructuralHash(PixelPass Self, Func<PixelPass, UInt128> Pass, Func<ImageSource, UInt128> Content) {
    private static readonly Func<Type, Shape> s_shapes = memoUnsafe<Type, Shape>(static type => new Shape(type));
    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> s_settled = [];

    internal (XxHash128 Digest, Seq<UInt128> Edges) Appended((XxHash128 Digest, Seq<UInt128> Edges) held, object? value) =>
        value is null
            ? (held.Digest.Integer((byte)0), held.Edges)
            : s_shapes(value.GetType()) switch { var shape => Typed(held.Digest.Integer(shape.Key), held.Edges, value, shape) };

    private (XxHash128 Digest, Seq<UInt128> Edges) Typed(XxHash128 digest, Seq<UInt128> edges, object value, Shape shape) =>
        value switch {
            PixelPass pass when !ReferenceEquals(pass, Self) => Pass(pass) switch { var edge => (digest.Integer(edge), edges.Add(edge)) },
            PixelPass => Fields((digest, edges), value, shape),
            ImageSource source => (digest.Integer(Content(source)), edges),
            Assembly library => (digest.Text(library.GetName().FullName), edges),
            string text => (digest.Text(text), edges),
            bool or byte or sbyte or short or ushort or char or int or uint or long or ulong or nint or nuint or Enum => (digest.Integer(Convert.ToInt64(value, CultureInfo.InvariantCulture)), edges),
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
            Delegate => throw new NotSupportedException(value.GetType().FullName),
            IConvertible<string> text => (digest.Text(text.ToValue()), edges),
            IConvertible<int> number => (digest.Integer(number.ToValue()), edges),
            IEnumerable items when shape.Unordered => Ordered((digest, edges), items),
            IEnumerable items when shape.Enumerated => toSeq(items.Cast<object?>()).Strict() switch { var listed => listed.Fold((digest.Integer(listed.Count), edges), Appended) },
            ValueType => Fields((digest, edges), value, shape),
            _ when s_settled.TryGetValue(value, out StrongBox<UInt128>? settled) => (digest.Integer(settled.Value), edges),
            _ => Fields((new XxHash128(), []), value, shape) switch {
                (var own, []) => (digest.Integer(s_settled.GetOrAdd(value, static (_, hashed) => new StrongBox<UInt128>(hashed.GetCurrentHashAsUInt128()), own).Value), edges),
                var (own, read) => (digest.Integer(own.GetCurrentHashAsUInt128()), edges + read),
            },
        };

    private (XxHash128 Digest, Seq<UInt128> Edges) Fields((XxHash128 Digest, Seq<UInt128> Edges) held, object value, Shape shape) =>
        shape.Fields.Fold(held, (written, field) => Appended(written, field.GetValue(value)));

    private (XxHash128 Digest, Seq<UInt128> Edges) Ordered((XxHash128 Digest, Seq<UInt128> Edges) held, IEnumerable items) =>
        toSeq(items.Cast<object?>()
            .Select(item => Appended((new XxHash128(), []), item) switch { var (own, read) => (Digest: own.GetCurrentHashAsUInt128(), Edges: read) })
            .OrderBy(static entry => entry.Digest)).Strict() switch {
                var entries => entries.Fold((Digest: held.Digest.Integer(entries.Count), held.Edges), static (written, entry) => (written.Digest.Integer(entry.Digest), written.Edges + entry.Edges)),
            };

    private sealed class Shape(Type type) {
        internal UInt128 Key { get; } = new XxHash128().Text(type.AssemblyQualifiedName ?? type.Name).GetCurrentHashAsUInt128();
        internal Seq<FieldInfo> Fields { get; } = Hierarchy(type).Bind(static level =>
            toSeq(level.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly).OrderBy(static field => field.Name, StringComparer.Ordinal))).Strict();
        internal bool Unordered { get; } = type.IsGenericType && (type.GetGenericTypeDefinition() == typeof(HashMap<,>) || type.GetGenericTypeDefinition() == typeof(LanguageExt.HashSet<>));
        internal bool Enumerated { get; } = type.IsAssignableTo(typeof(IEnumerable)) && !(type.IsGenericType && type.GetGenericTypeDefinition() == typeof(ImmutableArray<>));

        private static Seq<Type> Hierarchy(Type type) => Optional(type.BaseType).Map(Hierarchy).IfNone(Seq<Type>()).Add(type);
    }
}
