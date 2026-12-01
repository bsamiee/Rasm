using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using CoreFoundation;
using Foundation;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using TinyEXR;

namespace Rasm.Imaging.Metal.Encoding;

// --- [MODELS] --------------------------------------------------------------------------

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Table {
    public sealed record Pass(PixelPass Source) : Table;
    public sealed record Texels(ImmutableArray<Vector4> Values, int Width) : Table;
    public sealed record Lattice(Lut3D Values) : Table;
    public sealed record Curve(Lut1D Values) : Table;
}

public sealed record Binding(int Offset, Table Source);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct StepHeader(uint Stride, Vector3 Reserved) {
    internal static int Span => Unsafe.SizeOf<StepHeader>();
}

public sealed record Terms(ImmutableArray<byte> Bytes, Seq<Binding> Bindings) {
    public static Terms Empty { get; } = new([], []);

    public Terms Scalar(float value) => Written(value, sizeof(float));

    public Terms Signed(int value) => Written(value, sizeof(int));

    public Terms Count(uint value) => Written(value, sizeof(uint));

    public Terms Long(long value) => Written(value, sizeof(long));

    public Terms Flag(bool value) => Count(value ? 1u : 0u);

    public Terms Double(double value) => Written(value, sizeof(double));

    public Terms Pair(Vector2 value) => Written(value, 2 * sizeof(float));

    public Terms Vector(Vector3 value) => Written(new Vector4(value, 0f), 4 * sizeof(float));

    public Terms Vector(Vector4 value) => Written(value, 4 * sizeof(float));

    public Terms Matrix(Matrix4x4 value) => Written(value, 4 * sizeof(float));

    public Terms Texture(Table source) =>
        Aligned(sizeof(ulong)) switch { var at => at.Written(0UL, sizeof(ulong)) with { Bindings = at.Bindings.Add(new Binding(at.Bytes.Length, source)) } };

    public Terms Texture(Option<Table> source) => source.Match(Some: Texture, None: () => Written(0UL, sizeof(ulong)));

    public Terms Record(Terms content) =>
        content.Aligned(StepHeader.Span) switch {
            var body => Written(new StepHeader((uint)(StepHeader.Span + body.Bytes.Length), Vector3.Zero), StepHeader.Span) switch {
                var header => new Terms(header.Bytes.AddRange(body.Bytes), header.Bindings + body.Bindings.Map(binding => binding with { Offset = binding.Offset + header.Bytes.Length })),
            },
        };

    public Terms Record(Func<Terms, Terms> body) => Record(body(Empty));

    internal Terms Values<T>(ReadOnlySpan<T> values) where T : unmanaged =>
        Count((uint)values.Length) switch { var counted => counted with { Bytes = counted.Bytes.AddRange(MemoryMarshal.AsBytes(values)) } };

    public Call Called(string function) => new(function, Aligned(4 * sizeof(float)));

    private Terms Aligned(int alignment) =>
        (Bytes.Length % alignment) switch { 0 => this, var over => this with { Bytes = Bytes.AddRange(new byte[alignment - over]) } };

    private Terms Written<T>(T value, int alignment) where T : unmanaged =>
        Aligned(alignment) switch { var at => at with { Bytes = at.Bytes.AddRange(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value))) } };
}

public sealed record Call(string Function, Terms Terms);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct AcesTables(Matrix4x4 ReachToCone, Matrix4x4 ReachFromCone, Matrix4x4 LimitToCone, Matrix4x4 LimitFromCone, float Peak) {
    private const int HueSamples = 360;
    private const int WrappedSamples = 2;
    private const int Rows = 3;

    internal static PixelExtent Extent { get; } = PixelExtent.Validated(HueSamples + WrappedSamples, Rows).ThrowIfFail();
}

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct SignalColor(Vector4 Color) {
    internal static PixelExtent Extent { get; } = PixelExtent.Validated(1, 1).ThrowIfFail();
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Programs(IMTLDevice device) {
    private const string ProgramKernel = "color_program";
    private const string RunFunction = "color_run";
    private const string StepFunction = "next_step";

    private readonly AtomHashMap<Assembly, Fin<IMTLLibrary>> libraries = AtomHashMap<Assembly, Fin<IMTLLibrary>>();
    private readonly AtomHashMap<Seq<string>, Fin<IMTLComputePipelineState>> runs = AtomHashMap<Seq<string>, Fin<IMTLComputePipelineState>>();
    private readonly AtomHashMap<(Assembly Library, string Entry), Fin<IMTLComputePipelineState>> kernels = AtomHashMap<(Assembly Library, string Entry), Fin<IMTLComputePipelineState>>();

    // --- [PIPELINES]

    public IO<IMTLComputePipelineState> Run(Seq<string> functions) => IO.lift(() => runs.FindOrAdd(functions, () => Stitched(functions)));

    public IO<IMTLComputePipelineState> Kernel(Assembly library, string entry) =>
        IO.lift(() => kernels.FindOrAdd((library, entry), () =>
            from loaded in Library(library)
            from function in Function(loaded, entry)
            from pipeline in Refused(device.CreateComputePipelineState(function, out NSError error), error, entry)
            select pipeline));

    private Fin<IMTLComputePipelineState> Stitched(Seq<string> functions) =>
        from library in Library(typeof(Programs).Assembly)
        from linked in functions.Distinct().Add(StepFunction).Traverse(name => Function(library, name)).As()
        from stitched in Refused(device.CreateLibrary(new MTLStitchedLibraryDescriptor { FunctionGraphs = [Graph(functions)], Functions = [.. linked] }, out NSError? error), error, functions)
        from run in Function(stitched, RunFunction)
        from program in Function(library, ProgramKernel)
        from pipeline in Refused(
            device.CreateComputePipelineState(new MTLComputePipelineDescriptor { ComputeFunction = program, LinkedFunctions = Linked(run) }, MTLPipelineOption.None, out MTLComputePipelineReflection _, out NSError pipelineError),
            pipelineError, functions)
        select pipeline;

    private static MTLLinkedFunctions Linked(IMTLFunction run) {
        MTLLinkedFunctions linked = MTLLinkedFunctions.Create();
        linked.PrivateFunctions = [run];
        return linked;
    }

    private static MTLFunctionStitchingGraph Graph(Seq<string> functions) {
        (MTLFunctionStitchingInputNode color, MTLFunctionStitchingInputNode position, MTLFunctionStitchingInputNode extent, MTLFunctionStitchingInputNode first) = (new(0), new(1), new(2), new(3));
        Seq<MTLFunctionStitchingFunctionNode> nodes = functions.Fold(
            (Nodes: Seq<MTLFunctionStitchingFunctionNode>(), Color: (IMTLFunctionStitchingNode)color, Step: (IMTLFunctionStitchingNode)first),
            (state, name) => (state.Nodes.IsEmpty ? state.Step : new MTLFunctionStitchingFunctionNode(StepFunction, [state.Step], [])) switch {
                var step => new MTLFunctionStitchingFunctionNode(name, [state.Color, position, extent, step], []) switch {
                    var applied => (step is MTLFunctionStitchingFunctionNode advanced ? state.Nodes.Add(advanced).Add(applied) : state.Nodes.Add(applied), applied, step),
                },
            }).Nodes;
        return new MTLFunctionStitchingGraph(RunFunction, [.. nodes], nodes.LastOrDefault(), []);
    }

    // --- [LIBRARIES]

    private Fin<IMTLLibrary> Library(Assembly assembly) =>
        libraries.FindOrAdd(assembly, () =>
            from name in Optional(assembly.GetName().Name).ToFin(Fault.Of(MetalReason.Missing, assembly))
            from stream in Optional(assembly.GetManifestResourceStream($"{name}.metallib")).ToFin(Fault.Of(MetalReason.Missing, name))
            from library in Loaded(stream, name)
            select library);

    private Fin<IMTLLibrary> Loaded(Stream stream, string name) {
        using Stream owned = stream;
        byte[] bytes = GC.AllocateUninitializedArray<byte>(checked((int)owned.Length));
        owned.ReadExactly(bytes);
        return Refused(device.CreateLibrary(DispatchData.FromReadOnlySpan(bytes), out NSError error), error, name);
    }

    private static Fin<IMTLFunction> Function(IMTLLibrary library, string name) =>
        Optional(library.CreateFunction(name)).ToFin(Fault.Of(MetalReason.Missing, name));

    private static Fin<T> Refused<T>(T? made, NSError? error, object subject) where T : class =>
        Optional(made).ToFin(Fault.Of(MetalReason.Refused, subject, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Calls {

    // --- [ALPHA]

    internal static Call Unpremultiply { get; } = Positional(new PositionalOperation.Unpremultiply());

    internal static Call Premultiply { get; } = Positional(new PositionalOperation.Premultiply());

    // --- [COLOR]

    public static Seq<Call> Color(ColorTransform transform, PixelPass input) =>
        transform.Switch<PixelPass, Seq<Call>>(input,
            cube: static (_, cube) => [Terms.Empty.Count((uint)cube.Interpolation).Count((uint)cube.Lattice.Size).Vector(cube.Lattice.DomainMinimum).Vector(cube.Lattice.DomainMaximum)
                .Texture(new Table.Lattice(cube.Lattice)).Called(Named(cube))],
            channelCurve: static (_, curve) => [curve.Inversion
                .Match(
                    Some: inversion => inversion.Channels.Fold(Terms.Empty.Flag(true), static (terms, span) => terms.Flag(span.Rising).Signed(span.Start).Signed(span.End)),
                    None: () => toSeq(Range(0, 3)).Fold(Terms.Empty.Flag(false), static (terms, _) => terms.Flag(false).Signed(0).Signed(0)))
                .Vector(curve.Table.DomainMinimum).Vector(curve.Table.DomainMaximum).Count((uint)curve.Table.Length).Flag(curve.Table.HalfDomain).Flag(curve.HueAdjust)
                .Texture(new Table.Curve(curve.Table)).Called(Named(curve))],
            affine: static (_, affine) => [Terms.Empty.Matrix(affine.Matrix).Called(Named(affine))],
            range: static (_, range) => [Terms.Empty.Bound(range.Minimum).Bound(range.Maximum).Flag(range.Clamps).Called(Named(range))],
            log: static (_, log) => [Terms.Empty.Curve(log.Curve).Flag(log.Inverted).Called(Named(log))],
            exponent: static (_, exponent) => [Terms.Empty.Flag(exponent.Style.MonCurve).Flag(exponent.Style.Mirror).Flag(exponent.Style.PassThru).Flag(exponent.Style.Forward)
                .Vector(exponent.Power).Vector(exponent.Offset).Called(Named(exponent))],
            cdl: static (_, cdl) => [Terms.Empty.Flag(cdl.Style.Forward).Flag(cdl.Style.Clamps).Vector(cdl.Slope).Vector(cdl.Offset).Vector(cdl.Power).Scalar(cdl.Saturation)
                .Vector(CdlStyle.Luma).Called(Named(cdl))],
            transfer: static (_, transfer) => [Terms.Empty.Flag(transfer.Inverted).Transferred(transfer.Function).Called(Named(transfer, transfer.Function))],
            gamutCompression: static (_, compression) => [Terms.Empty.Vector(compression.Compression.Threshold).Vector(compression.Compression.Limit).Scalar(compression.Compression.Power)
                .Flag(compression.Inverted).Called(Named(compression))],
            primary: static (_, primary) => [Terms.Empty.Vector(primary.Correction.Offset).Scalar(primary.Correction.Anchor).Vector(primary.Correction.Scale).Scalar(primary.Correction.Black)
                .Scalar(primary.Correction.White).Vector(primary.Correction.Power).Vector(primary.Working.Luminance).Scalar(primary.Correction.Saturation).Scalar(primary.Correction.Vibrance)
                .Scalar(primary.Correction.ClampBlack).Scalar(primary.Correction.ClampWhite).Called(Named(primary))],
            tone: static (_, tone) => [Terms.Empty.Styled(tone.Style).Count((uint)tone.Zones.Count).Texture(Zones(tone.Zones)).Called(Named(tone))],
            rgbCurve: static (_, curve) => [Terms.Empty.Styled(curve.Style).Scalar(curve.PreserveHue).Texture(Knotted([Some(curve.Red), Some(curve.Green), Some(curve.Blue), Some(curve.Master)]))
                .Called(Named(curve))],
            hueCurve: static (_, curve) => [Terms.Empty.Styled(curve.Style).Vector(curve.Working.Luminance).Texture(Knotted(toSeq(HueCurveKind.Items).Map(kind => curve.Curves.Find(kind))))
                .Called(Named(curve))],
            hueRange: static (_, range) => [Terms.Empty.Vector(range.Qualifier.Center).Vector(range.Qualifier.Width).Vector(range.Qualifier.Softness).Styled(range.Style).Vector(range.Working.Luminance)
                .Scalar(range.Shift).Scalar(range.Saturation).Scalar(range.Gain).Flag(range.Isolated).Called(Named(range))],
            wheels: static (_, wheels) => [Terms.Empty.Wheel(wheels.Controls.Global).Wheel(wheels.Controls.Shadows).Wheel(wheels.Controls.Midtones).Wheel(wheels.Controls.Highlights)
                .Scalar(wheels.Controls.ShadowsEnd).Scalar(wheels.Controls.HighlightsStart).Scalar(wheels.Controls.HighlightsWidth).Vector(wheels.Working.Luminance).Called(Named(wheels))],
            ramp: static (_, ramp) => [Terms.Empty.Vector(ramp.Working.Luminance).Count((uint)ramp.Colors.Samples.Length).Scalar(ramp.Colors.Sampling.Offset)
                .Texture(new Table.Pass(new PixelPass.Point(Colors(ramp.Colors), ramp.TableEncoding)))
                .Texture(new Table.Texels([.. ramp.Colors.Samples.Select(static sample => new Vector4(sample.W, 0f, 0f, 0f))], ramp.Colors.Samples.Length)).Called(Named(ramp))],
            toneCurve: static (input, curve) => [Terms.Empty.Scalar(curve.PreserveHue).Shaped(curve.Shape, input).Called(Named(curve, curve.Shape))],
            aces: static (_, aces) => [Terms.Empty.Flag(aces.Inverted).Scalar((float)aces.Rendering.Peak.Nits.ToDouble()).Matrix(AcesRendering.ReachToCone).Matrix(AcesRendering.ReachFromCone)
                .Matrix(aces.Rendering.LimitToCone).Matrix(aces.Rendering.LimitFromCone)
                .Texture(new Table.Pass(new PixelPass.Kernel(
                    new PixelKernel<AcesTables>(new AcesTables(AcesRendering.ReachToCone, AcesRendering.ReachFromCone, aces.Rendering.LimitToCone, aces.Rendering.LimitFromCone, (float)aces.Rendering.Peak.Nits.ToDouble())),
                    [], AcesTables.Extent)))
                .Called(Named(aces))],
            eetf: static (_, eetf) => [Terms.Empty.Scalar((float)eetf.Source.Nits.ToDouble()).Scalar((float)eetf.Peak.Nits.ToDouble()).Scalar(eetf.Black).Scalar(eetf.KneeOffset)
                .Scalar((float)eetf.Signal.Range.WhiteLuminance).Scalar((float)eetf.Signal.Range.MaxLuminance).Called(Named(eetf))],
            negativeDesaturation: static (_, desaturation) => [Terms.Empty.Called(Named(desaturation))],
            pbrNeutral: static (_, neutral) => [Terms.Empty.Called(Named(neutral))],
            photoreceptor: static (input, receptor) => [Terms.Empty.Scalar(receptor.Intensity).Flag(receptor.Contrast.IsSome).Scalar(receptor.Contrast.IfNone(0f)).Scalar(receptor.Light)
                .Scalar(receptor.Chromatic).Vector(receptor.Working.Luminance)
                .Statistics(receptor.Statistics, [FrameStatistic.LogMean, FrameStatistic.LogMaximum, FrameStatistic.LogMinimum, FrameStatistic.MeanColor], input, receptor.Working)
                .Called(Named(receptor))],
            film: static (_, film) => [Terms.Empty.Stock(film.Stock).Matrix(film.Extension).Matrix(film.Back).Called(Named(film))],
            sequence: static (input, sequence) => sequence.Steps.Bind(step => Color(step, input)));

    // --- [POSITIONAL]

    public static Call Positional(PositionalOperation operation) =>
        operation.Switch(
            pull: static pull => pull.Field.Switch(Terms.Empty.Texture(new Table.Pass(Lit(pull.Color))).Scalar(pull.Color.Linear.W),
                illumination: static (terms, illumination) => terms.Projected(illumination.Lens),
                coverage: static (terms, coverage) => terms.Field(coverage.Field, Matrix3x2.Identity).Scalar(coverage.Band)).Called(Named(pull, pull.Field)),
            matte: static matte => Terms.Empty.Texture(new Table.Pass(matte.Table)).Called(Named(matte)),
            worldPosition: static world => Terms.Empty.Camera(world.Camera).Matrix(world.Axes).Called(Named(world)),
            photonNoise: static noise => Terms.Empty.Scalar(noise.Shot).Scalar(noise.Read).Vector(noise.Mix).Vector(noise.Working.Luminance).Seeded(noise.Seed).Called(Named(noise)),
            grain: static grain => Terms.Empty.Texture(new Table.Pass(grain.Draws)).Vector(grain.Mix).Scalar(grain.Bias).Vector(grain.Working.Luminance).Scalar(grain.Bands.Shadows)
                .Scalar(grain.Bands.Midtones).Scalar(grain.Bands.Highlights).Scalar(grain.Bands.Edge).Scalar(grain.Bands.Span).Scalar(grain.Bands.Width).Scalar(grain.Bands.Exposure)
                .Called(Named(grain)),
            sharpen: static sharpen => Terms.Empty.Texture(new Table.Pass(sharpen.Laplacian)).Texture(new Table.Pass(sharpen.Rise)).Scalar(sharpen.Amount).Scalar(sharpen.Scale)
                .Called(Named(sharpen)),
            brightPass: static bright => Terms.Empty.Scalar(bright.Threshold).Scalar(bright.Knee).Called(Named(bright)),
            raster: static raster => Terms.Empty.Signed(raster.Lines).Flag(raster.Interlaced).Long(raster.Count).Pair(raster.Beam).Scalar(raster.Mask.Gap).Pair(raster.Mask.Period)
                .Pair(raster.Mask.Shift).Scalar((float)raster.Pitch).Scalar(raster.Strength).Scalar((float)raster.Depth).Called(Named(raster)),
            snow: static snow => Terms.Empty.Signed(snow.Lines).Scalar((float)snow.Length).Scalar(snow.Amount).Scalar(snow.Density).Scalar(snow.Hum).Scalar((float)snow.HumPhase)
                .Vector(snow.Luma).Seeded(snow.Seed).Called(Named(snow)),
            crossColor: static cross => Terms.Empty.Texture(new Table.Pass(cross.Lowpass)).Signed(cross.Standard.Lines).Scalar((float)cross.Standard.LineRate)
                .Scalar((float)cross.Standard.Subcarrier(1)).Flag(cross.Standard.Alternates).Signed(cross.Lines).Long(cross.Count).Scalar(cross.Amount).Called(Named(cross)),
            channels: static channels => Terms.Empty.Texture(new Table.Pass(channels.Source)).Signed(channels.Map[0]).Signed(channels.Map[1]).Signed(channels.Map[2]).Signed(channels.Map[3])
                .Called(Named(channels)),
            opaque: static opaque => Terms.Empty.Called(Named(opaque)),
            unpremultiply: static unpremultiply => Terms.Empty.Called(Named(unpremultiply)),
            premultiply: static premultiply => Terms.Empty.Called(Named(premultiply)),
            edgeSource: static edge => edge.Source.Switch(Terms.Empty,
                color: static (terms, _) => terms,
                hue: static (terms, _) => terms,
                saturation: static (terms, _) => terms,
                value: static (terms, _) => terms,
                alpha: static (terms, _) => terms,
                luma: static (terms, luma) => terms.Vector(luma.Working.Luminance)).Called(Named(edge, edge.Source)),
            bokehDepth: static depth => Terms.Empty.Camera(depth.Camera).Scalar((float)depth.Cap).Called(Named(depth)),
            reciprocal: static reciprocal => Terms.Empty.Called(Named(reciprocal)));

    // --- [QUANTIZATION]

    public static Call Threshold(QuantizationScheme.Threshold threshold) =>
        Terms.Empty.Scalar(threshold.Levels.MaxCode).Scalar(threshold.Amount).Scalar(threshold.PreserveHue).Scalar(threshold.Cell).Thresholds(threshold.Thresholds)
            .Called(Named(threshold, threshold.Thresholds));

    public static Call Diffused(QuantizationScheme.Diffused diffused) =>
        Terms.Empty.Scalar(diffused.Levels.MaxCode).Scalar(diffused.Amount).Count((uint)diffused.Kernel.Weights.Width).Count((uint)diffused.Kernel.Weights.Height).Signed(diffused.Kernel.Offset)
            .Texture(Texels(diffused.Kernel.Weights)).Called(Named(diffused));

    public static Call Jpeg(QuantizationScheme.Jpeg jpeg) =>
        Terms.Empty.Signed(jpeg.Codec.Quality).Count(KernelCodes.Ordinal(JpegColor.Items, jpeg.Codec.Color)).Signed(jpeg.Generations).Flag(jpeg.Coded.IsSome)
            .Count((uint)jpeg.Coded.Map(static coded => coded.Width).IfNone(0)).Count((uint)jpeg.Coded.Map(static coded => coded.Height).IfNone(0)).Called(Named(jpeg));

    // --- [COMPOSITING]

    public static Call Composited(PixelPass.Composited composited) =>
        composited.Compositing.Masks.Fold(
                Terms.Empty.Count(composited.Compositing.Mode.BlendModeKey).Scalar(composited.Compositing.Opacity).Count((uint)composited.Compositing.Alpha)
                    .Count((uint)composited.Compositing.Masks.Count),
                static (terms, mask) => terms.Record(content => mask.Key.Switch(
                    content.Count(KernelCodes.Ordinal(MaskOperation.Items, mask.Operation)).Flag(mask.Inverted).Count(KernelCodes.Code<MaskKey>(mask.Key)).Texture(mask.Matte.Map(static matte => (Table)new Table.Pass(matte))),
                    alpha: static (keyed, _) => keyed,
                    lightness: static (keyed, lightness) => keyed.Vector(lightness.Working.Luminance),
                    luminance: static (keyed, luminance) => keyed.Vector(luminance.Working.Luminance).Pair(new Vector2(luminance.Levels.Low, luminance.Levels.High)),
                    clipping: static (keyed, clipping) => keyed.Pair(new Vector2(clipping.Levels.Low, clipping.Levels.High)))))
            .Called(Named(composited));

    // --- [WARPING]

    public static Call Warped(PixelPass.Warped warped) =>
        warped.Samples.Fold(Terms.Empty.Count((uint)warped.Samples.Count), static (terms, sample) => terms.Record(content => content.Vector(sample.Gains).Mapped(sample.Map)))
            .Called(Named(warped));

    // --- [GENERATED]

    public static Option<Call> Generated(ProceduralField field) =>
        field.Switch<Option<Call>>(
            normals: static normals => Terms.Empty.Seeded(normals.Seed).Flag(normals.Lines.IsSome).Signed(normals.Lines.IfNone(0)).Called(Named(normals)),
            tiled: static tiled => Terms.Empty.Texture(new Table.Pass(tiled.Tile)).Seeded(tiled.Seed).Called(Named(tiled)),
            spectral: static _ => None,
            distance: static distance => Terms.Empty.Field(distance.Field, distance.Frame).Called(Named(distance)),
            coverage: static coverage => Terms.Empty.Field(coverage.Field, coverage.Frame).Scalar(coverage.Growth).Scalar(coverage.Band).Called(Named(coverage)),
            focus: static focus => Terms.Empty.Field(focus.Region, focus.Frame).Scalar(focus.Feather).Signed(focus.Power).Scalar(focus.Cap).Called(Named(focus)),
            spread: static spread => spread.Function.Switch<ProceduralField.Spread, Option<Call>>(spread,
                veiling: static (owner, veiling) => Terms.Empty.Scalar((float)veiling.DegreesPerPixel).Called(Named(owner, veiling)),
                diffraction: static (_, _) => None,
                bokeh: static (owner, bokeh) => Terms.Empty.Iris(bokeh.Iris).Scalar((float)bokeh.Fringe).Vector(bokeh.Radii).Called(Named(owner, bokeh))),
            surface: static surface => surface.Glass.Switch(Terms.Empty.Scalar(surface.Scale).Scalar(surface.Held).Seeded(surface.Seed),
                raindrops: static (terms, drops) => terms.Scalar(drops.Density).Scalar(drops.Size).Scalar(drops.Variation).Scalar(drops.Softness).Scalar(drops.Lens).Scalar(drops.Trails)
                    .Scalar((float)drops.Direction.Radians.ToDouble()).Scalar(drops.Fall),
                blocks: static (terms, _) => terms,
                canvas: static (terms, _) => terms,
                frosted: static (terms, frosted) => terms.Octaves(frosted.Octaves),
                tinyLens: static (terms, _) => terms).Called(Named(surface, surface.Glass)),
            glyphs: static _ => None,
            stMap: static stMap => Terms.Empty.Mapped(stMap.Map).Signed(stMap.Source.Width).Signed(stMap.Source.Height).Called(Named(stMap)),
            noise: static noise => Terms.Empty.Noise(noise.Source).Matrix(new Matrix4x4(noise.Frame)).Scalar(noise.Time).Seeded(noise.Seed).Called(Named(noise, noise.Source.Basis)));

    // --- [TABLES]

    private static readonly ConditionalWeakTable<ColorRamp, PixelPass> Ramps = new();

    public static PixelPass Lit(SignalLight light) =>
        new PixelPass.Point(new PixelPass.Kernel(new PixelKernel<SignalColor>(new SignalColor(new Vector4(light.Linear.AsVector3(), 1f))), [], SignalColor.Extent), light.Encoding);

    internal static Seq<PixelPass> Lights(ImageFilter filter) =>
        filter.Switch<Seq<SignalLight>>(
            gaussian: static _ => [],
            separable: static _ => [],
            convolution: static _ => [],
            box: static _ => [],
            integral: static _ => [],
            laplacian: static _ => [],
            dilate: static _ => [],
            scale: static _ => [],
            transpose: static _ => [],
            distanceTransform: static _ => [],
            cumulativeSum: static _ => [],
            normalScores: static _ => [],
            bloom: static _ => [],
            ghosts: static _ => [],
            bokehGather: static _ => [],
            localTone: static _ => [],
            kuwaharaQuadrants: static _ => [],
            kuwaharaSectors: static _ => [],
            edgeResponse: static _ => [],
            lines: static lines => [lines.Line, lines.Under],
            outlines: static outlines => outlines.Strokes.Map(static stroke => stroke.Color) + outlines.Paper.ToSeq()).Map(Lit);

    public static Table Texels(ReadOnlyMemory2D<float> values) =>
        new Table.Texels([.. values.Span.ToArray().Cast<float>().Select(static value => new Vector4(value, 0f, 0f, 0f))], values.Width);

    private static PixelPass Colors(ColorRamp ramp) =>
        Ramps.GetValue(ramp, static held => PixelExtent.Validated(held.Samples.Length, 1).Map(PixelPass (extent) => new PixelPass.Data(new ImageSource.Frame(new PixelFrame(default, extent, extent, block => {
            Span<Vector4> opaque = MemoryMarshal.Cast<float, Vector4>(block);
            for (int x = 0; x < opaque.Length; x++)
                opaque[x] = new Vector4(held.Samples[x].AsVector3(), 1f);
        })))).ThrowIfFail());

    private static Table Zones(Seq<ToneZone> zones) =>
        Rows(zones.Bind(static zone => Seq(zone.Red, zone.Green, zone.Blue, zone.Master)).Map(static curve => curve.Switch(
            kept: static kept => Seq(new Vector4(KernelCodes.Code<ZoneCurve>(kept), 0f, 0f, 0f), Vector4.Zero) + Knots(None),
            forward: static forward => Seq(new Vector4(KernelCodes.Code<ZoneCurve>(forward), 0f, 0f, 0f), Vector4.Zero) + Knots(Some(forward.Knots)),
            inverse: static inverse => Seq(new Vector4(KernelCodes.Code<ZoneCurve>(inverse), inverse.Anchor, inverse.Gain, 0f), Vector4.Zero) + Knots(Some(inverse.Knots)),
            tailed: static tailed => Seq(new Vector4(KernelCodes.Code<ZoneCurve>(tailed), tailed.Below.Anchor, tailed.Below.Gain, 0f), new Vector4(tailed.Start, tailed.Quadratic, tailed.Linear, tailed.Constant))
                + Knots(Some(tailed.Below.Knots)))));

    private static Table Knotted(Seq<Option<CurveKnots>> curves) => Rows(curves.Map(Knots));

    private static Seq<Vector4> Knots(Option<CurveKnots> knots) =>
        knots.Match(
            Some: static curve => new Vector4(curve.X.Length, curve.Period.IfNone(0f), curve.Period.IsSome ? 1f : 0f, 0f)
                .Cons(toSeq(Range(0, curve.X.Length)).Map(knot => new Vector4(curve.X[knot], curve.Y[knot], curve.Slopes[knot], 0f))),
            None: static () => Seq(Vector4.Zero));

    private static Table Rows(Seq<Seq<Vector4>> rows) =>
        rows.Map(static row => row.Count).Max(1) switch {
            var width => new Table.Texels([.. rows.Bind(row => row + toSeq(Enumerable.Repeat(Vector4.Zero, width - row.Count)))], width),
        };

    // --- [CODES]

    internal static string Named(object value) => JsonNamingPolicy.SnakeCaseLower.ConvertName(value.GetType().Name);

    internal static string Named(object value, object variant) => $"{Named(value)}_{Named(variant)}";

    // --- [WRITERS]

    extension(Terms terms) {
        private Terms Bound(Option<(float In, float Out)> bound) =>
            terms.Flag(bound.IsSome).Pair(bound.Map(static held => new Vector2(held.In, held.Out)).IfNone(Vector2.Zero));

        private Terms Curve(LogCurve curve) =>
            terms.Scalar(curve.Base).Vector(curve.LogSideSlope).Vector(curve.LogSideOffset).Vector(curve.LinSideSlope).Vector(curve.LinSideOffset).Flag(curve.Camera.IsSome)
                .Vector(curve.Camera.Map(static camera => camera.LinSideBreak).IfNone(Vector3.Zero)).Vector(curve.Camera.Map(static camera => camera.LinearSlope).IfNone(Vector3.Zero));

        internal Terms Transferred(Transfer function) =>
            function.Switch(terms,
                linear: static (written, _) => written,
                gamma: static (written, gamma) => written.Scalar(gamma.Exponent).Scalar(gamma.Offset),
                pq: static (written, pq) => written.Scalar((float)pq.Range.WhiteLuminance).Scalar((float)pq.Range.MaxLuminance),
                hlg: static (written, hlg) => written.Scalar((float)hlg.Range.WhiteLuminance).Scalar((float)hlg.Range.MaxLuminance).Vector(Gamut.Rec2020.Luminance),
                acesCc: static (written, _) => written,
                log: static (written, log) => log.Lower.Match(
                    Some: lower => lower.Switch(written.Curve(log.Curve).Flag(true).Count(KernelCodes.Code<LowerSegment>(lower)),
                        logarithmic: static (segment, logarithmic) => segment.Scalar(logarithmic.Joint).Curve(logarithmic.Curve),
                        power: static (segment, power) => segment.Scalar(power.Joint).Scalar(power.Scale).Scalar(power.Shift).Scalar(power.Exponent)),
                    None: () => written.Curve(log.Curve).Flag(false)));

        internal Terms Styled(GradingStyle style) => style.Encoding.Match(Some: curve => terms.Scalar(style.SaturationScale).Flag(true).Curve(curve), None: () => terms.Scalar(style.SaturationScale).Flag(false));

        private Terms Wheel(GradingRgbm wheel) => terms.Vector(new Vector4(wheel.Red, wheel.Green, wheel.Blue, wheel.Master));

        private Terms Level(WhiteLevel level, PixelPass input) =>
            level.Switch(terms,
                @fixed: static (written, held) => written.Scalar(held.Value).Flag(false).Texture(None),
                measured: (written, measured) => written.Scalar(0f).Flag(true).Texture(Statistic(input, measured.Statistic, measured.Working)));

        private Terms Statistics(Seq<FrameStatistic> read, Seq<FrameStatistic> slots, PixelPass input, Gamut working) =>
            slots.Fold(terms, (written, slot) => written.Texture(read.Find(statistic => ReferenceEquals(statistic, slot)).Map(statistic => Statistic(input, statistic, working))));

        private Terms Shaped(ToneCurveShape shape, PixelPass input) =>
            shape.Switch((Terms: terms, Input: input),
                sigmoid: static (state, sigmoid) => state.Terms.Scalar(sigmoid.White).Scalar(sigmoid.Paper).Scalar(sigmoid.Offset).Scalar(sigmoid.Exponent).Scalar(sigmoid.Skew),
                segmented: static (state, segmented) => state.Terms.Pair(segmented.Toe).Pair(segmented.Shoulder).Scalar(segmented.End).Scalar(segmented.Top).Scalar(segmented.Gamma)
                    .Scalar(segmented.White),
                drago: static (state, drago) => state.Terms.Scalar(drago.Bias).Level(drago.White, state.Input).Scalar(drago.Scale),
                reinhard: static (state, _) => state.Terms,
                reinhardExtended: static (state, extended) => state.Terms.Level(extended.White, state.Input),
                hable: static (state, hable) => state.Terms.Scalar(hable.A).Scalar(hable.B).Scalar(hable.C).Scalar(hable.D).Scalar(hable.E).Scalar(hable.F)
                    .Level(hable.White, state.Input));

        private Terms Stock(FilmStock stock) =>
            terms.Scalar(stock.PreExposure).Vector(stock.PreFilter).Vector(stock.Scale).Vector(stock.Rotation).Vector(stock.Multiplier).Pair(stock.LogRange).Pair(stock.Toe)
                .Pair(stock.Shoulder).Scalar(stock.NegativeExposure).Scalar(stock.NegativeDensity).Vector(stock.Backlight).Scalar(stock.PrintExposure).Scalar(stock.PrintDensity)
                .Flag(stock.BlackPoint.IsSome).Scalar(stock.BlackPoint.IfNone(0f)).Vector(stock.PostFilter).Vector(stock.Weights).Scalar(stock.MidtoneSaturation)
                .Pair(stock.MidtoneWindow);

        internal Terms Seeded(HashSeed seed) => terms.Signed(seed.Seed).Count(seed.Period).Count(seed.Stream);

        internal Terms Seeded(Option<HashSeed> seed) =>
            seed.Match(Some: held => terms.Flag(true).Seeded(held), None: () => terms.Flag(false).Signed(0).Count(0u).Count(0u));

        private Terms Octaves(Octaves octaves) => terms.Scalar(octaves.Detail).Scalar(octaves.Roughness).Scalar(octaves.Lacunarity);

        internal Terms Iris(Iris iris) =>
            terms.Signed(iris.Blades).Scalar((float)iris.Rotation).Scalar((float)iris.Roundness).Scalar((float)iris.Obstruction).Scalar((float)iris.Squeeze).Scalar((float)iris.Circumradius);

        internal Terms Projected(Projection lens) =>
            lens.Switch(
                terms.Count(KernelCodes.Code<Projection>(lens)).Flag(lens.Upright).Count((uint)lens.Extent.Width).Count((uint)lens.Extent.Height).Count(KernelCodes.Ordinal(WrapMode.Items, lens.Wrap.Across))
                    .Count(KernelCodes.Ordinal(WrapMode.Items, lens.Wrap.Down)),
                rectilinear: static (written, rectilinear) => written.Lens(Some(rectilinear.Window), rectilinear.Distortion, 0f, 0f, Vector2.Zero, 1f),
                fitted: static (written, fitted) => written.Lens(Some(fitted.Distorted.Window), fitted.Distorted.Distortion, 0f, 0f, Vector2.Zero, fitted.Alpha),
                orthographic: static (written, orthographic) => written.Lens(Some(orthographic.Window), None, 0f, 0f, Vector2.Zero, 1f),
                equirectangular: static (written, _) => written.Lens(None, None, 0f, 0f, Vector2.Zero, 1f),
                cylindrical: static (written, cylindrical) => written.Lens(Some(cylindrical.Window), None, 0f, 0f, Vector2.Zero, 1f),
                equidistant: static (written, equidistant) => written.Lens(None, None, (float)equidistant.Sweep.Radians.ToDouble(), 0f, Vector2.Zero, 1f),
                equisolid: static (written, equisolid) => written.Lens(None, None, (float)equisolid.Sweep.Radians.ToDouble(), (float)equisolid.FocalRatio, Vector2.Zero, 1f),
                stereographic: static (written, stereographic) => written.Lens(None, None, (float)stereographic.Sweep.Radians.ToDouble(), 0f, Vector2.Zero, 1f),
                panini: static (written, panini) => written.Lens(None, None, (float)panini.Field.Radians.ToDouble(), 0f, new Vector2(panini.Distance, panini.Compression), 1f));

        private Terms Lens(Option<ViewWindow> window, Option<LensDistortion> distortion, float sweep, float ratio, Vector2 panini, float alpha) =>
            terms.Pair(window.Map(static held => held.Center).IfNone(Vector2.Zero)).Pair(window.Map(static held => held.Size).IfNone(Vector2.Zero)).Flag(distortion.IsSome)
                .Scalar(distortion.Map(static lens => (float)lens.K1).IfNone(0f)).Scalar(distortion.Map(static lens => (float)lens.K2).IfNone(0f))
                .Scalar(distortion.Map(static lens => (float)lens.P1).IfNone(0f)).Scalar(distortion.Map(static lens => (float)lens.P2).IfNone(0f))
                .Scalar(distortion.Map(static lens => (float)lens.K3).IfNone(0f)).Scalar(distortion.Map(static lens => (float)lens.Fold).IfNone(0f)).Scalar(sweep).Scalar(ratio).Pair(panini)
                .Scalar(alpha);

        internal Terms Camera(Camera camera) =>
            camera.Focus.Match(
                Some: focus => terms.Matrix(camera.ViewToWorld).Projected(camera.Lens).Flag(true).Scalar((float)focus.FocalLength.Meters.ToDouble())
                    .Scalar((float)focus.FocusDistance.Meters.ToDouble()).Scalar((float)focus.FNumber),
                None: () => terms.Matrix(camera.ViewToWorld).Projected(camera.Lens).Flag(false).Scalar(0f).Scalar(0f).Scalar(0f));

        private Terms Noise(NoiseSource source) =>
            source.Basis.Switch(
                terms.Scalar(source.ScaleX).Scalar(source.ScaleY).Scalar(source.DriftX).Scalar(source.DriftY).Scalar(source.Evolution).Count(KernelCodes.Code<NoiseBasis>(source.Basis)),
                perlin: static (written, perlin) => written.Signed(perlin.Dimensions.Key).Octaves(perlin.Octaves).Scalar(perlin.Distortion).Count(KernelCodes.Ordinal(Fractal.Items, perlin.Fractal))
                    .Scalar(perlin.Offset).Scalar(perlin.Gain),
                voronoi: static (written, voronoi) => written.Signed(voronoi.Noise.Dimensions.Key).Octaves(voronoi.Noise.Octaves).Count(KernelCodes.Ordinal(VoronoiFeature.Items, voronoi.Noise.Feature))
                    .Scalar(voronoi.Noise.Exponent).Scalar(voronoi.Noise.Randomness).Scalar(voronoi.Noise.Smoothness),
                gabor: static (written, gabor) => written.Signed(gabor.Dimensions.Key).Scalar(gabor.Frequency).Scalar(gabor.Anisotropy).Scalar((float)gabor.Orientation.Radians.ToDouble()),
                magic: static (written, magic) => written.Signed(magic.Noise.Depth).Scalar(magic.Noise.Distortion),
                wave: static (written, wave) => written.Signed(wave.Dimensions.Key).Octaves(wave.Octaves).Scalar(wave.Distortion).Count(KernelCodes.Ordinal(WaveForm.Items, wave.Form))
                    .Count(KernelCodes.Ordinal(WaveProfile.Items, wave.Profile)).Scalar((float)wave.Phase.Radians.ToDouble()).Scalar(wave.DetailScale),
                white: static (written, white) => written.Signed(white.Dimensions.Key));

        private Terms Thresholds(ThresholdMap thresholds) =>
            thresholds.Switch(terms,
                rounding: static (written, _) => written,
                ordered: static (written, ordered) => written.Count((uint)ordered.Thresholds.Width).Count((uint)ordered.Thresholds.Height).Texture(Texels(ordered.Thresholds)),
                whiteNoise: static (written, _) => written,
                blueNoise: static (written, _) => written.Texture(new Table.Pass(ThresholdMap.BlueNoise.Texture)));

        private Terms Field(DistanceField field, Matrix3x2 frame) =>
            Postfix(field, frame) switch {
                var program => program.Fold(
                    terms.Count((uint)program.Count).Count((uint)program.Scan(0, static (depth, instruction) => depth + instruction.Change).Max(0)),
                    static (written, instruction) => written.Count(instruction.Code).Matrix(new Matrix4x4(instruction.Frame)).Vector(instruction.First).Vector(instruction.Second)),
            };

        private Terms Mapped(CoordinateMap map) =>
            map.Switch(
                terms,
                stMap: static (written, st) => written.Record(content => content.Header(st).Texture(new Table.Pass(st.Coordinates))),
                offsets: static (written, offsets) => written.Record(content => content.Header(offsets).Texture(new Table.Pass(offsets.Plane))),
                gradient: static (written, gradient) => written.Record(content => content.Header(gradient).Texture(new Table.Pass(gradient.Height)).Matrix(new Matrix4x4(gradient.Gain))
                    .Texture(gradient.Plane.Map(static plane => (Table)new Table.Pass(plane)))),
                composed: static (written, composed) => written.Mapped(composed.Second).Mapped(composed.First),
                planar: static (written, planar) => written.Record(content => content.Header(planar).Matrix(planar.Homography)),
                reprojection: static (written, reprojection) => written.Record(content => content.Header(reprojection).Projected(reprojection.Output).Projected(reprojection.Input)
                    .Vector(new Vector4(reprojection.Turn.X, reprojection.Turn.Y, reprojection.Turn.Z, reprojection.Turn.W))),
                displacement: static (written, displacement) => written.Record(content => content.Header(displacement).Pair(displacement.Center).Displaced(displacement.Field)),
                polar: static (written, polar) => written.Record(content => content.Header(polar).Flag(polar.Inverse).Pair(polar.Center)),
                shaken: static (written, shaken) => written.Record(content => content.Header(shaken).Pair(shaken.Motion.Offset).Scalar(shaken.Motion.Rotation).Pair(shaken.Motion.Scale)
                    .Pair(shaken.Motion.Skew).Pair(shaken.Motion.Pivot).Matrix(new Matrix4x4(shaken.Placed)).Scalar(shaken.Shake.Time).Scalar(shaken.Shake.Shutter).Scalar(shaken.Shake.Rate)
                    .Pair(shaken.Shake.Amplitude).Scalar(shaken.Shake.Rotation).Scalar(shaken.Shake.Zoom).Octaves(shaken.Shake.Octaves).Seeded(shaken.Shake.Seed).Scalar(shaken.Share)));

        private Terms Header(CoordinateMap map) =>
            terms.Count(KernelCodes.Code<CoordinateMap>(map)).Count(KernelCodes.Ordinal(Sampling.Items, map.Sampling)).Count(KernelCodes.Ordinal(WrapMode.Items, map.Wrap.Across)).Count(KernelCodes.Ordinal(WrapMode.Items, map.Wrap.Down));

        private Terms Displaced(Displacement field) =>
            field.Switch(terms.Count(KernelCodes.Code<Displacement>(field)),
                twirl: static (written, twirl) => written.Scalar(twirl.Angle).Scalar(twirl.Radius).Scalar(twirl.Falloff).Signed(twirl.Arms).Scalar(twirl.ArmOffset),
                bulge: static (written, bulge) => written.Scalar(bulge.Amount).Pair(bulge.Axes).Scalar(bulge.Radius),
                wave: static (written, wave) => written.Count(KernelCodes.Ordinal(WaveProfile.Items, wave.Profile)).Signed(wave.Count).Pair(new Vector2(wave.Wavelength.Low, wave.Wavelength.High))
                    .Pair(new Vector2(wave.Amplitude.Low, wave.Amplitude.High)).Pair(wave.Amount).Scalar(wave.Direction).Scalar(wave.Spread).Scalar(wave.Shift).Flag(wave.Rings.IsSome)
                    .Scalar(wave.Rings.Map(static ring => (float)ring.Turn.Radians.ToDouble()).IfNone(0f)).Scalar(wave.Rings.Map(static ring => (float)ring.Radius).IfNone(0f))
                    .Seeded(wave.Seed),
                turbulence: static (written, turbulence) => written.Noise(turbulence.Source).Pair(turbulence.Amount).Scalar(turbulence.Depth).Seeded(turbulence.Seed),
                kaleidoscope: static (written, kaleidoscope) => written.Signed(kaleidoscope.Count).Scalar(kaleidoscope.Rotation).Scalar(kaleidoscope.Zoom));
    }

    // --- [FIELDS]

    private sealed record Instruction(uint Code, Matrix3x2 Frame, Vector4 First, Vector4 Second, int Change);

    private static Seq<Instruction> Postfix(DistanceField field, Matrix3x2 frame) =>
        field.Switch<Matrix3x2, Seq<Instruction>>(frame,
            empty: static (frame, empty) => [Leaf(empty, frame, Vector4.Zero, Vector4.Zero)],
            ellipse: static (frame, ellipse) => [Leaf(ellipse, frame, new Vector4(ellipse.Half, ellipse.Exponent, 0f), Vector4.Zero)],
            box: static (frame, box) => [Leaf(box, frame, new Vector4(box.Half, box.Roundness, 0f), Vector4.Zero)],
            polygon: static (frame, polygon) => [Leaf(polygon, frame, new Vector4(polygon.Half, polygon.Sides, polygon.Inset), new Vector4(polygon.Roundness, 0f, 0f, 0f))],
            ring: static (frame, ring) => [Leaf(ring, frame, new Vector4(ring.Half, ring.Exponent, ring.Inset), Vector4.Zero)],
            cross: static (frame, cross) => [Leaf(cross, frame, new Vector4(cross.Half, cross.Inset, cross.Roundness), Vector4.Zero)],
            heart: static (frame, heart) => [Leaf(heart, frame, new Vector4(heart.Half, 0f, 0f), Vector4.Zero)],
            triangle: static (frame, triangle) => [Leaf(triangle, frame, new Vector4(triangle.Half, triangle.Apex, triangle.Roundness), Vector4.Zero)],
            capsule: static (frame, capsule) => [Leaf(capsule, frame, new Vector4(capsule.Start, capsule.End.X, capsule.End.Y), new Vector4(capsule.From, capsule.To, 0f, 0f))],
            placed: static (frame, placed) =>
                Postfix(placed.Field, frame * Matrix3x2.CreateTranslation(-placed.Center) * Matrix3x2.CreateRotation(-(float)placed.Rotation.Radians.ToDouble())),
            inverted: static (frame, inverted) => Postfix(inverted.Field, frame).Add(Operator(inverted, 0f, 0)),
            union: static (frame, union) => (Postfix(union.First, frame) + Postfix(union.Second, frame)).Add(Operator(union, union.Smoothing, -1)),
            difference: static (frame, difference) => (Postfix(difference.First, frame) + Postfix(difference.Second, frame)).Add(Operator(difference, difference.Smoothing, -1)),
            intersection: static (frame, intersection) => (Postfix(intersection.First, frame) + Postfix(intersection.Second, frame)).Add(Operator(intersection, intersection.Smoothing, -1)),
            morph: static (frame, morph) => (Postfix(morph.First, frame) + Postfix(morph.Second, frame)).Add(Operator(morph, morph.Progress, -1)));

    private static Instruction Leaf(DistanceField node, Matrix3x2 frame, Vector4 first, Vector4 second) => new(KernelCodes.Code<DistanceField>(node), frame, first, second, 1);

    private static Instruction Operator(DistanceField node, float value, int change) => new(KernelCodes.Code<DistanceField>(node), Matrix3x2.Identity, new Vector4(value, 0f, 0f, 0f), Vector4.Zero, change);

    private static Table Statistic(PixelPass input, FrameStatistic statistic, Gamut working) => new Table.Pass(new PixelPass.Measured(input, new Measurement.Luminance(statistic, working)));
}
