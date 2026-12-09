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

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial record Work {
    public sealed record Frame : Work;
    public sealed record Guide(GuideRole Role) : Work;
    public sealed record Data(ImageSource Source) : Work;
    public sealed record Cached(IMTLTexture Texture) : Work;
    public sealed record FusedChain(PixelPass Source, Seq<KernelDispatch> Steps) : Work;
    public sealed record Kernel(KernelDispatch Dispatch, Seq<PixelPass> Textures, Seq<PixelTable> Tables, Option<PixelExtent> Extent) : Work {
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

    internal UInt128 Digest(PixelPass pass) {
        if (_digests.TryGetValue(pass, out UInt128 known))
            return known;
        PixelPass resolved = Resolved(pass);
        UInt128 digest = ReferenceEquals(resolved, pass) ? Lower(pass) : Digest(resolved);
        _digests[pass] = digest;
        return digest;
    }

    private UInt128 Lower(PixelPass pass) {
        Work work = Lowering(pass);
        XxHash128 digest = new();
        Seq<UInt128> edges = HashWork(digest, pass, work).Distinct().Strict();
        UInt128 key = digest.GetCurrentHashAsUInt128();
        _lowered.TryAdd(key, new Node(key, work, edges, Readers: 0, Bound(key, work, edges), Key: None));
        return key;
    }

    private Seq<UInt128> HashWork(XxHash128 digest, PixelPass self, Work work) =>
        work.Switch(
            (Self: this, Digest: digest, Hash: new StructuralHash(self, Digest, content)),
            frame: static (state, frame) => state.Hash.Appended(state.Digest, frame),
            guide: static (state, guide) => state.Hash.Appended(state.Digest, guide),
            data: static (state, data) => state.Hash.Appended(state.Digest, data),
            cached: static (state, cached) => state.Hash.Appended(state.Digest, cached),
            fusedChain: static (state, chain) => state.Self.HashChain(state.Digest, chain),
            kernel: static (state, kernel) => state.Self.HashKernel(state.Digest, kernel),
            filtered: static (state, filtered) => state.Hash.Appended(state.Digest, filtered),
            measured: static (state, measured) => state.Hash.Appended(state.Digest, measured),
            convolved: static (state, convolved) => state.Hash.Appended(state.Digest, convolved),
            spectrum: static (state, spectrum) => state.Hash.Appended(state.Digest, spectrum),
            sorted: static (state, sorted) => state.Hash.Appended(state.Digest, sorted),
            palettized: static (state, palettized) => state.Hash.Appended(state.Digest, palettized),
            glyphs: static (state, glyphs) => state.Hash.Appended(state.Digest, glyphs),
            denoised: static (state, denoised) => state.Hash.Appended(state.Digest, denoised),
            upscaled: static (state, upscaled) => state.Hash.Appended(state.Digest, upscaled));

    private Seq<UInt128> HashChain(XxHash128 digest, Work.FusedChain chain) {
        UInt128 source = Digest(chain.Source);
        _ = digest.Integer(1).Integer(source).Integer(chain.Steps.Count);
        return chain.Steps.Fold(Seq(source), (edges, step) => edges + HashDispatch(digest, step));
    }

    private Seq<UInt128> HashKernel(XxHash128 digest, Work.Kernel kernel) {
        _ = digest.Integer(2).Integer(kernel.Textures.Count).Integer(kernel.Tables.Count);
        Seq<UInt128> edges = HashDispatch(digest, kernel.Dispatch);
        edges = kernel.Textures.Fold(edges, (held, pass) => Digest(pass) switch { var edge => Wrote(digest.Integer(edge), held.Add(edge)) });
        foreach (PixelTable table in kernel.Tables)
            _ = digest.Integer(TexturePool.Digest(table));
        kernel.Extent.Iter(extent => _ = digest.Integer(extent.Width).Integer(extent.Height));
        return kernel.Coded.Bind(static coded => coded.Resampling).Match(
            Some: steps => (steps.Into + steps.Back).Fold(Wrote(digest.Integer(steps.Into.Count).Integer(steps.Back.Count), edges), (held, step) => held + HashDispatch(digest, step)),
            None: () => edges);
    }

    private Seq<UInt128> HashDispatch(XxHash128 digest, KernelDispatch dispatch) {
        _ = digest.Text(dispatch.Library.GetName().FullName).Text(dispatch.Function).Bytes(dispatch.Parameters.Bytes.AsSpan())
            .Integer(dispatch.WorkUnits).Flag(dispatch.Wavefront.IsSome).Integer(dispatch.Wavefront.IfNone(0)).Integer(dispatch.Parameters.Bindings.Count);
        return dispatch.Parameters.Bindings.Fold(Seq<UInt128>(), (edges, binding) => {
            _ = digest.Integer(binding.Offset);
            return binding.Source.Switch(
                (Self: this, Digest: digest, Edges: edges),
                pass: static (state, held) => state.Self.Digest(held.Source) switch { var edge => Wrote(state.Digest.Integer(0).Integer(edge), state.Edges.Add(edge)) },
                texels: static (state, texels) => Wrote(state.Digest.Integer(1).Integer(TexturePool.Digest(texels)), state.Edges),
                lattice: static (state, lattice) => Wrote(state.Digest.Integer(2).Integer(TexturePool.Digest(lattice)), state.Edges),
                curve: static (state, curve) => Wrote(state.Digest.Integer(3).Integer(TexturePool.Digest(curve)), state.Edges));
        });
    }

    private static Seq<UInt128> Wrote(XxHash128 _, Seq<UInt128> edges) => edges;

    // --- [CONTENT]

    internal Seq<Node> Identified(PixelPass root) {
        _ = Digest(root);
        return toSeq(_lowered.Values).Filter(static node => node.Retained).Bind(static node => node.Bound.ToSeq().Flatten()).Distinct().Map(digest => _lowered[digest]).Strict();
    }

    private Option<Seq<UInt128>> Bound(UInt128 digest, Work work, Seq<UInt128> inputs) =>
        work is Work.Frame or Work.Guide ? Some(Seq(digest))
        : work is Work.Upscaled { Pass.Method: not UpscaleMethod.Spatial } ? None
        : inputs.Traverse(input => _lowered[input].Bound).As().Map(static bound => bound.Flatten().Distinct().Strict());

    private static Option<TextureKey> Key(Node node, HashMap<UInt128, UInt128> contents) =>
        node.Bound.Filter(bound => bound.IsEmpty || node.Retained)
            .Bind(bound => bound.Traverse(digest => contents.Find(digest)).As())
            .Map(held => TextureKey.Pass(node.Digest) with { Content = held.IsEmpty ? default : held.Fold(new XxHash128(), static (digest, content) => digest.Integer(content)).GetCurrentHashAsUInt128() });

    // --- [SCHEDULE]

    private sealed record Schedule(HashMap<UInt128, Seq<UInt128>> Readers, HashMap<UInt128, Node> Kept, Seq<UInt128> Order);

    internal Seq<Node> Compiled(PixelPass root, HashMap<UInt128, UInt128> contents, Func<TextureKey, Option<IMTLTexture>> cached) {
        UInt128 top = Digest(root);
        Schedule schedule = toSeq(_lowered.Values).FoldBack(new Schedule(HashMap((top, Seq<UInt128>())), [], []), (held, node) => Visited(held, node with { Key = Key(node, contents) }, cached));
        return schedule.Order.Map(digest => schedule.Kept[digest]).Strict();
    }

    private Schedule Visited(Schedule held, Node node, Func<TextureKey, Option<IMTLTexture>> cached) =>
        held.Readers.Find(node.Digest).Map(readers =>
                (node.Key.Bind(cached).Map(texture => Kept(held, node with { Work = new Work.Cached(texture), Inputs = [], Readers = readers.Count }))
                 || Fuse(held, node, readers).Map(outer => Read(held with { Kept = held.Kept.SetItem(outer.Digest, outer) }, node.Inputs, outer.Digest)))
                .IfNone(() => Kept(held, node with { Readers = readers.Count })))
            .IfNone(held);

    private static Schedule Kept(Schedule held, Node node) => Read(held with { Kept = held.Kept.Add(node.Digest, node), Order = node.Digest.Cons(held.Order) }, node.Inputs, node.Digest);

    private static Schedule Read(Schedule held, Seq<UInt128> inputs, UInt128 reader) =>
        held with { Readers = inputs.Fold(held.Readers, (readers, input) => readers.AddOrUpdate(input, found => found.Exists(known => known == reader) ? found : found.Add(reader), Seq(reader))) };

    // --- [FUSION]

    private Option<Node> Fuse(Schedule held, Node inner, Seq<UInt128> readers) =>
        (inner.Work, readers) is (Work.FusedChain before, [var single])
        && held.Kept[single] is { Work: Work.FusedChain after } outer
        && outer.Constant == inner.Constant
        && Digest(after.Source) == inner.Digest
        && !after.Steps.Bind(Sources).Exists(source => Digest(source) == inner.Digest)
            ? Some(outer with { Work = new Work.FusedChain(before.Source, Joined(before.Steps, after.Steps)), Inputs = (inner.Inputs + outer.Inputs.Filter(input => input != inner.Digest)).Distinct() })
            : None;

    private static Seq<PixelPass> Sources(KernelDispatch dispatch) =>
        dispatch.Parameters.Bindings.Choose(static binding => binding.Source is TextureBinding.Pass held ? Some(held.Source) : None);

    private static Seq<KernelDispatch> Joined(Seq<KernelDispatch> inner, Seq<KernelDispatch> outer) =>
        inner.Last == ShaderCalls.Premultiply && outer.Head == ShaderCalls.Unpremultiply ? inner.Take(inner.Count - 1) + outer.Tail : inner + outer;

    // --- [LOWERING]

    private static bool IsIdentity(ColorTransform transform) =>
        transform is ColorTransform.Transfer { Function: Transfer.Linear }
        || (transform is ColorTransform.Sequence sequence && sequence.Steps.ForAll(IsIdentity));

    private static PixelPass Resolved(PixelPass pass) =>
        pass.Switch(
            frame: static frame => frame,
            guide: static guide => guide,
            image: static image => new PixelPass.Positional(new PixelPass.Data(image.Source), new PositionalOperation.Premultiply()),
            data: static data => data,
            point: static point => point.Transform.Steps.IsEmpty || point.Transform.Steps.ForAll(IsIdentity) ? Resolved(point.Input) : point,
            positional: static positional =>
                positional.Operation is PositionalOperation.EdgeSource { Source: EdgeSource.Color }
                    ? Resolved(positional.Input)
                    : positional.Operation is PositionalOperation.Unpremultiply && Resolved(positional.Input) is PixelPass.Positional { Operation: PositionalOperation.Premultiply } premultiplied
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
            quantized: static quantized => quantized.Scheme.Switch(quantized,
                uniform: static (owner, _) => owner,
                posterized: static (owner, _) => owner,
                palette: static (owner, _) => owner,
                jpeg: static (owner, jpeg) => jpeg switch {
                    { Generations: <= 0, Coded.IsNone: true } => Resolved(owner.Input),
                    { Generations: > 0, Encoding: not Transfer.Linear } =>
                        new PixelPass.Point(new PixelPass.Quantized(new PixelPass.Point(owner.Input, jpeg.Encoding.Encode), jpeg with { Encoding = new Transfer.Linear() }), jpeg.Encoding.Decode),
                    _ => owner,
                }),
            sorted: static sorted => sorted.Order is SortOrder.Spans { Direction.Transposed: true } spans ? spans.Pass(sorted.Input) : sorted,
            denoised: static denoised => denoised,
            upscaled: static upscaled => upscaled,
            kernel: static kernel => kernel);

    private static Seq<KernelDispatch> Straight(Seq<KernelDispatch> steps) => ShaderCalls.Unpremultiply.Cons(steps).Add(ShaderCalls.Premultiply);

    private static Seq<KernelDispatch> ColorSteps(ColorTransform transform, PixelPass input) =>
        IsIdentity(transform) ? [] : Straight(transform.Steps.Bind(step => ShaderCalls.Color(step, input)));

    private static PixelPass.Positional Unpremultiplied(PixelPass pass) => new(pass, new PositionalOperation.Unpremultiply());

    private static Measurement Compared(Measurement measurement) => measurement is Measurement.Comparison comparison ? new Measurement.Comparison(Unpremultiplied(comparison.Reference)) : measurement;

    private static Work Lowering(PixelPass pass) =>
        pass.Switch(
            frame: static _ => new Work.Frame(),
            guide: static guide => new Work.Guide(guide.Role),
            image: static image => Lowering(Resolved(image)),
            data: static data => new Work.Data(data.Source),
            point: static point => new Work.FusedChain(point.Input, ColorSteps(point.Transform, point.Input)),
            positional: static positional => new Work.FusedChain(positional.Input, [ShaderCalls.Positional(positional.Operation)]),
            filtered: static filtered => new Work.Filtered(filtered, ShaderCalls.Lights(filtered.Filter)),
            warped: static warped => new Work.Kernel(ShaderCalls.Warped(warped), [warped.Input], [], None),
            generated: static generated => ShaderCalls.Generated(generated.Field).Match<Work>(
                Some: dispatch => new Work.Kernel(dispatch, [], [], Some(generated.Extent)),
                None: () => generated.Field is ProceduralField.Glyphs glyphs ? new Work.Glyphs(glyphs, generated.Extent) : new Work.Spectrum(generated)),
            convolved: static convolved => new Work.Convolved(convolved),
            composited: static composited => new Work.Kernel(ShaderCalls.Composited(composited), [composited.Backdrop, composited.Layer], [], None),
            measured: static measured => new Work.Measured(Unpremultiplied(measured.Input), Compared(measured.Measurement)),
            quantized: static quantized => quantized.Scheme.Switch(quantized,
                uniform: static (owner, uniform) => uniform.Method.Pattern.Match<Work>(
                    Left: _ => new Work.FusedChain(owner.Input, Straight([ShaderCalls.Uniform(uniform)])),
                    Right: _ => new Work.Kernel(ShaderCalls.Uniform(uniform), [owner.Input], [], None)),
                posterized: static (owner, posterized) => new Work.FusedChain(owner.Input, Straight([ShaderCalls.Posterized(posterized)])),
                palette: static (owner, palette) => new Work.Palettized(owner.Input, palette, ShaderCalls.Palette(palette)),
                jpeg: static (owner, jpeg) => new Work.Kernel(
                    Parameters.Of(new Jpeg_parameters {
                        quality = jpeg.Codec.Quality, color = jpeg.Codec.Color.Code, generations = jpeg.Generations, has_coded = jpeg.Coded.IsSome.Flag,
                        width = (uint)jpeg.Coded.Map(static coded => coded.Width).IfNone(0), height = (uint)jpeg.Coded.Map(static coded => coded.Height).IfNone(0),
                    }).Called(ShaderCalls.Named(jpeg)) with { WorkUnits = 576L * long.Max(jpeg.Generations, 1) },
                    [owner.Input], [], None) {
                    Coded = jpeg.Coded.Map(coded => (coded, jpeg.Generations <= 0
                        ? Some((ColorSteps(jpeg.Encoding.Encode, owner.Input), ColorSteps(jpeg.Encoding.Decode, owner.Input))) : None)),
                }),
            sorted: static sorted => new Work.Sorted(sorted),
            denoised: static denoised => new Work.Denoised(denoised),
            upscaled: static upscaled => new Work.Upscaled(upscaled),
            kernel: static kernel => new Work.Kernel(ShaderCalls.Kernel(kernel.Function), kernel.Arguments, kernel.Function.Tables, Some(kernel.Extent)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed record StructuralHash(PixelPass Self, Func<PixelPass, UInt128> Pass, Func<ImageSource, UInt128> Content) {
    private static readonly AtomHashMap<Type, Shape> s_shapes = AtomHashMap<Type, Shape>();
    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> s_settled = [];

    internal Seq<UInt128> Appended(XxHash128 digest, object? value) =>
        value is null
            ? Wrote(digest.Integer((byte)0))
            : s_shapes.FindOrAdd(value.GetType(), () => Shape.Of(value.GetType())) switch { var shape => Typed(digest.Integer(shape.Key), value, shape) };

    private Seq<UInt128> Typed(XxHash128 digest, object value, Shape shape) =>
        value switch {
            PixelPass pass when !ReferenceEquals(pass, Self) => Pass(pass) switch { var edge => Wrote(digest.Integer(edge)).Add(edge) },
            PixelPass => Fields(digest, value, shape),
            ImageSource source => Wrote(digest.Integer(Content(source))),
            Assembly library => Wrote(digest.Text(library.GetName().FullName)),
            string text => Wrote(digest.Text(text)),
            bool flag => Wrote(digest.Flag(flag)),
            byte or sbyte or short or ushort or char or int or uint or long or ulong or nint or nuint or Enum => Wrote(digest.Integer(Convert.ToInt64(value, CultureInfo.InvariantCulture))),
            Half number => Wrote(digest.Integer(BitConverter.HalfToUInt16Bits(number))),
            float number => Wrote(digest.Integer(BitConverter.SingleToUInt32Bits(number))),
            double number => Wrote(digest.Integer(BitConverter.DoubleToUInt64Bits(number))),
            byte[] bytes => Wrote(digest.Bytes(bytes)),
            int[] numbers => Wrote(digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan()))),
            float[] numbers => Wrote(digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan()))),
            double[] numbers => Wrote(digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan()))),
            Vector4[] numbers => Wrote(digest.Bytes(MemoryMarshal.AsBytes(numbers.AsSpan()))),
            ReadOnlyMemory<byte> bytes => Wrote(digest.Bytes(bytes.Span)),
            ReadOnlyMemory2D<float> grid => Wrote(toSeq(Range(0, grid.Height)).Fold(digest.Integer(grid.Height).Integer(grid.Width), (written, row) => written.Bytes(MemoryMarshal.AsBytes(grid.Span.GetRowSpan(row))))),
            Delegate => throw new NotSupportedException(shape.Type.FullName),
            IConvertible<string> text => Wrote(digest.Text(text.ToValue())),
            IConvertible<int> number => Wrote(digest.Integer(number.ToValue())),
            IEnumerable items when shape.Unordered => Ordered(digest, toSeq(items.Cast<object?>()).Map(Child).Strict()),
            IEnumerable items when shape.Enumerated => toSeq(items.Cast<object?>()).Strict() switch { var listed => listed.Fold(Wrote(digest.Integer(listed.Count)), (edges, item) => edges + Appended(digest, item)) },
            _ when shape.Type.IsValueType => Fields(digest, value, shape),
            _ when s_settled.TryGetValue(value, out StrongBox<UInt128>? settled) => Wrote(digest.Integer(settled.Value)),
            _ => Settles(digest, value, shape),
        };

    private Seq<UInt128> Settles(XxHash128 digest, object value, Shape shape) {
        (UInt128 own, Seq<UInt128> edges) = Child(value, shape);
        if (edges.IsEmpty)
            _ = s_settled.TryAdd(value, new StrongBox<UInt128>(own));
        return Wrote(digest.Integer(own)) + edges;
    }

    private Seq<UInt128> Fields(XxHash128 digest, object value, Shape shape) => shape.Fields.Fold(Seq<UInt128>(), (edges, field) => edges + Appended(digest, field.GetValue(value)));

    private (UInt128 Digest, Seq<UInt128> Edges) Child(object value, Shape shape) =>
        new XxHash128() switch { var own => Fields(own, value, shape) switch { var edges => (own.GetCurrentHashAsUInt128(), edges) } };

    private (UInt128 Digest, Seq<UInt128> Edges) Child(object? value) =>
        new XxHash128() switch { var own => Appended(own, value) switch { var edges => (own.GetCurrentHashAsUInt128(), edges) } };

    private static Seq<UInt128> Ordered(XxHash128 digest, Seq<(UInt128 Digest, Seq<UInt128> Edges)> entries) =>
        toSeq(entries.OrderBy(static entry => entry.Digest)).Fold(Wrote(digest.Integer(entries.Count)), (edges, entry) => Wrote(digest.Integer(entry.Digest)) + edges + entry.Edges);

    private static Seq<UInt128> Wrote(XxHash128 _) => [];

    private sealed record Shape(Type Type, UInt128 Key, Seq<FieldInfo> Fields, bool Unordered, bool Enumerated) {
        internal static Shape Of(Type type) =>
            new(type,
                new XxHash128().Text(type.AssemblyQualifiedName ?? type.Name).GetCurrentHashAsUInt128(),
                Hierarchy(type).Bind(static level => toSeq(level.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly).OrderBy(static field => field.Name, StringComparer.Ordinal))).Strict(),
                type.IsGenericType && (type.GetGenericTypeDefinition() == typeof(HashMap<,>) || type.GetGenericTypeDefinition() == typeof(LanguageExt.HashSet<>)),
                typeof(IEnumerable).IsAssignableFrom(type) && !(type.IsGenericType && type.GetGenericTypeDefinition() == typeof(ImmutableArray<>)));

        private static Seq<Type> Hierarchy(Type type) => Optional(type.BaseType).Map(Hierarchy).IfNone(Seq<Type>()).Add(type);
    }
}
