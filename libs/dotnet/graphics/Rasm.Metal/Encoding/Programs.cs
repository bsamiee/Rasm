using System.Buffers.Binary;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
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

namespace Rasm.Metal.Encoding;

// --- [MODELS] --------------------------------------------------------------------------

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial record Table {
    public sealed record Pass(PixelPass Source) : Table;
    public sealed record Texels(ImmutableArray<Vector4> Values, int Width) : Table;
    public sealed record Lattice(Lut3D Values) : Table;
    public sealed record Curve(Lut1D Values) : Table;
}

internal sealed record Binding(int Offset, Table Source);

internal sealed record Parameters(ImmutableArray<byte> Bytes, Seq<Binding> Bindings) {
    internal static readonly int Span = Unsafe.SizeOf<StepHeader>();

    internal static Parameters Empty { get; } = new([], []);

    internal static Parameters Of<T>(T value) where T : unmanaged => Of(_ => value);

    internal static Parameters Of<T>(Func<Func<Table, TableTexture>, T> written) where T : unmanaged {
        Seq<Table> tables = [];
        T value = written(table => {
            tables = tables.Add(table);
            return new TableTexture { Handle = (ulong)tables.Count };
        });
        ImmutableArray<byte> bytes = [.. MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value))];
        return new Parameters(bytes, Slots<T>.Offsets
            .Map(offset => (Offset: offset, Handle: BinaryPrimitives.ReadUInt64LittleEndian(bytes.AsSpan(offset..))))
            .Filter(static slot => slot.Handle is not 0)
            .Map(slot => new Binding(slot.Offset, tables[(int)slot.Handle - 1])));
    }

    internal Parameters Record(Parameters content) =>
        (Aligned(Span), content.Aligned(Span)) switch {
            var (at, body) => new Parameters(
                at.Bytes.AddRange(Of(new StepHeader { Stride = (uint)(Span + body.Bytes.Length) }).Bytes).AddRange(body.Bytes),
                at.Bindings + body.Bindings.Map(binding => binding with { Offset = binding.Offset + at.Bytes.Length + Span })),
        };

    internal Call Called(string function) => new(typeof(Call).Assembly, function, Aligned(Span));

    private Parameters Aligned(int alignment) =>
        (Bytes.Length % alignment) switch { 0 => this, var over => this with { Bytes = Bytes.AddRange(new byte[alignment - over]) } };

    private static class Slots<T> where T : unmanaged {
        internal static readonly Seq<int> Offsets = Within(typeof(T)).Map(static slot => slot.Shift + (slot.Path.IsEmpty ? 0 : Offset([.. slot.Path]))).Strict();

        private static int Offset(FieldInfo[] path) {
            object boxed = default(T);
            TypedReference slot = TypedReference.MakeTypedReference(boxed, path);
            return (int)Unsafe.ByteOffset(ref Unsafe.As<T, byte>(ref Unsafe.Unbox<T>(boxed)), ref Unsafe.As<TableTexture, byte>(ref __refvalue(slot, TableTexture)));
        }
    }

    private static Seq<(Seq<FieldInfo> Path, int Shift)> Within(Type type) =>
        type switch {
            _ when type == typeof(TableTexture) => [([], 0)], { IsPrimitive: true } or { IsEnum: true } => [],
            _ when type.GetCustomAttribute<InlineArrayAttribute>() is { Length: var length } && type.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic) is [var element] =>
                toSeq(Range(0, length)).Bind(index => Within(element.FieldType).Map(slot => (element.Cons(slot.Path), slot.Shift + (index * RuntimeHelpers.SizeOf(element.FieldType.TypeHandle))))),
            _ => toSeq(type.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic)).Bind(static field => Within(field.FieldType).Map(slot => (field.Cons(slot.Path), slot.Shift))),
        };
}

internal sealed record Call(Assembly Library, string Function, Parameters Parameters) {
    internal long Taps { get; init; } = 1L;
    internal Option<int> Wavefront { get; init; }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Programs(IMTLDevice device) : IDisposable {
    private const string ProgramKernel = "color_program";
    private const string RunFunction = "color_run";
    private const string StepFunction = "next_step";
    private const int PipelineCapacity = 256;

    private readonly AtomHashMap<Assembly, Fin<IMTLLibrary>> libraries = AtomHashMap<Assembly, Fin<IMTLLibrary>>();
    private readonly IScopedCache<Seq<string>, IMTLComputePipelineState> runs =
        new ConcurrentLruBuilder<Seq<string>, IMTLComputePipelineState>().WithCapacity(PipelineCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly IScopedCache<(Assembly Library, string Entry), IMTLComputePipelineState> kernels =
        new ConcurrentLruBuilder<(Assembly Library, string Entry), IMTLComputePipelineState>().WithCapacity(PipelineCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();

    // --- [PIPELINES]

    internal IO<Lifetime<IMTLComputePipelineState>> Run(Seq<string> functions) => use(IO.lift(() => Cached(runs, functions, () => Stitched(functions))));

    internal IO<Lifetime<IMTLComputePipelineState>> Kernel(Assembly library, string entry) =>
        use(IO.lift(() => Cached(kernels, (library, entry), () =>
            from loaded in Library(library)
            from function in Function(loaded, entry)
            from pipeline in Refused(device.CreateComputePipelineState(function, out NSError error), error, entry)
            select pipeline)));

    internal static Fin<Lifetime<T>> Cached<TKey, T>(IScopedCache<TKey, T> cache, TKey key, Func<Fin<T>> create) where TKey : notnull where T : IDisposable {
        if (cache.ScopedTryGet(key, out Lifetime<T>? held) && held is not null)
            return held;
        held?.Dispose();
        return create().Map(made => {
            bool adopted = false;
            Lifetime<T> lifetime = cache.ScopedGetOrAdd(key, _ => {
                adopted = true;
                return new Scoped<T>(made);
            });
            if (!adopted)
                made.Dispose();
            return lifetime;
        });
    }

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
        using MTLFunctionStitchingInputNode color = new(0);
        using MTLFunctionStitchingInputNode position = new(1);
        using MTLFunctionStitchingInputNode extent = new(2);
        using MTLFunctionStitchingInputNode first = new(3);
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

    // --- [RELEASE]

    public void Dispose() {
        runs.Clear();
        kernels.Clear();
        foreach (Fin<IMTLLibrary> library in libraries.Values)
            library.IfSucc(static loaded => loaded.Dispose());
        libraries.Clear();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Calls {

    // --- [ALPHA]

    internal static Call Unpremultiply { get; } = Positional(new PositionalOperation.Unpremultiply());

    internal static Call Premultiply { get; } = Positional(new PositionalOperation.Premultiply());

    // --- [COLOR]

    internal static Seq<Call> Color(ColorTransform transform, PixelPass input) =>
        transform.Switch(input,
            cube: static (_, cube) => [Parameters.Of(bind => new CubeParameters {
                Interpolation = cube.Interpolation.Code(), Size = (uint)cube.Lattice.Size, DomainMinimum = cube.Lattice.DomainMinimum, DomainMaximum = cube.Lattice.DomainMaximum,
                Lattice = bind(new Table.Lattice(cube.Lattice)),
            }).Called(Named(cube))],
            channelCurve: static (_, curve) => [Parameters.Of(bind => new ChannelCurveParameters {
                DomainMinimum = curve.Table.DomainMinimum, DomainMaximum = curve.Table.DomainMaximum, Length = (uint)curve.Table.Length, HalfDomain = curve.Table.HalfDomain.Flag,
                HueAdjust = curve.HueAdjust.Flag, Inverted = curve.Inversion.IsSome.Flag,
                Red = Spanned(curve.Inversion, 0), Green = Spanned(curve.Inversion, 1), Blue = Spanned(curve.Inversion, 2), Table = bind(new Table.Curve(curve.Table)),
            }).Called(Named(curve))],
            affine: static (_, affine) => [Parameters.Of(new AffineParameters { Matrix = affine.Matrix }).Called(Named(affine))],
            range: static (_, range) => [Parameters.Of(new RangeParameters {
                HasMinimum = range.Minimum.IsSome.Flag, Minimum = range.Minimum.Map(static bound => new Vector2(bound.In, bound.Out)).IfNone(Vector2.Zero),
                HasMaximum = range.Maximum.IsSome.Flag, Maximum = range.Maximum.Map(static bound => new Vector2(bound.In, bound.Out)).IfNone(Vector2.Zero), Clamps = range.Clamps.Flag,
            }).Called(Named(range))],
            log: static (_, log) => [Parameters.Of(new LogParameters { Curve = log.Curve.Parameters, Inverted = log.Inverted.Flag }).Called(Named(log))],
            exponent: static (_, exponent) => [Parameters.Of(new ExponentParameters {
                MonCurve = exponent.Style.MonCurve.Flag, Mirror = exponent.Style.Mirror.Flag, PassThru = exponent.Style.PassThru.Flag, Forward = exponent.Style.Forward.Flag,
                Power = exponent.Power, Offset = exponent.Offset,
            }).Called(Named(exponent))],
            cdl: static (_, cdl) => [Parameters.Of(new CdlParameters {
                Forward = cdl.Style.Forward.Flag, Clamps = cdl.Style.Clamps.Flag, Slope = cdl.Slope, Offset = cdl.Offset, Power = cdl.Power, Saturation = cdl.Saturation, Luma = CdlStyle.Luma,
            }).Called(Named(cdl))],
            transfer: static (_, transfer) => transfer.Function is Transfer.Linear ? [] : [Transferred(transfer.Function, transfer.Inverted).Called(Named(transfer, transfer.Function))],
            gamutCompression: static (_, compression) => [Parameters.Of(new GamutCompressionParameters {
                Threshold = compression.Compression.Threshold, Limit = compression.Compression.Limit, Power = compression.Compression.Power, Inverted = compression.Inverted.Flag,
            }).Called(Named(compression))],
            primary: static (_, primary) => [Parameters.Of(new PrimaryParameters {
                Offset = primary.Correction.Offset, Anchor = primary.Correction.Anchor, Scale = primary.Correction.Scale, Black = primary.Correction.Black, White = primary.Correction.White,
                Power = primary.Correction.Power, Luminance = primary.Working.Luminance, Saturation = primary.Correction.Saturation, Vibrance = primary.Correction.Vibrance,
                ClampBlack = primary.Correction.ClampBlack, ClampWhite = primary.Correction.ClampWhite,
            }).Called(Named(primary))],
            tone: static (_, tone) => [Parameters.Of(bind => new ToneParameters { Style = tone.Style.Parameters, Zones = bind(Zones(tone.Zones)) }).Called(Named(tone))],
            rgbCurve: static (_, curve) => [Parameters.Of(bind => new RgbCurveParameters {
                Style = curve.Style.Parameters, PreserveHue = curve.PreserveHue, Curves = bind(Knotted([Some(curve.Red), Some(curve.Green), Some(curve.Blue), Some(curve.Master)])),
            }).Called(Named(curve))],
            hueCurve: static (_, curve) => [Parameters.Of(bind => new HueCurveParameters {
                Style = curve.Style.Parameters, Luminance = curve.Working.Luminance, Curves = bind(Knotted(toSeq(HueCurveKind.Items.OrderBy(static kind => kind.Code)).Map(kind => curve.Curves.Find(kind)))),
            }).Called(Named(curve))],
            hueRange: static (_, range) => [Parameters.Of(new HueRangeParameters {
                Center = range.Qualifier.Center, Width = range.Qualifier.Width, Softness = range.Qualifier.Softness, Style = range.Style.Parameters, Luminance = range.Working.Luminance,
                Shift = range.Shift, Saturation = range.Saturation, Gain = range.Gain, Isolated = range.Isolated.Flag,
            }).Called(Named(range))],
            wheels: static (_, wheels) => [Parameters.Of(new WheelsParameters {
                Global = Wheel(wheels.Controls.Global), Shadows = Wheel(wheels.Controls.Shadows), Midtones = Wheel(wheels.Controls.Midtones), Highlights = Wheel(wheels.Controls.Highlights),
                ShadowsEnd = wheels.Controls.ShadowsEnd, HighlightsStart = wheels.Controls.HighlightsStart, HighlightsWidth = wheels.Controls.HighlightsWidth, Luminance = wheels.Working.Luminance,
            }).Called(Named(wheels))],
            ramp: static (_, ramp) => [Parameters.Of(bind => new RampParameters {
                Luminance = ramp.Working.Luminance, Offset = ramp.Colors.Sampling.Offset, Colors = bind(new Table.Pass(new PixelPass.Point(Colors(ramp.Colors), ramp.TableEncoding))),
                Opacity = bind(new Table.Texels([.. ramp.Colors.Samples.Select(static sample => new Vector4(sample.W, 0f, 0f, 0f))], ramp.Colors.Samples.Length)),
            }).Called(Named(ramp))],
            toneCurve: static (input, curve) => [Shaped(curve, input).Called(Named(curve, curve.Shape))],
            aces: static (_, aces) => [Parameters.Of(bind => new AcesTables {
                ReachToCone = AcesRendering.ReachToCone, ReachFromCone = AcesRendering.ReachFromCone, LimitToCone = aces.Rendering.LimitToCone, LimitFromCone = aces.Rendering.LimitFromCone,
                Peak = (float)aces.Rendering.Peak.Nits.ToDouble(),
            } switch {
                var rendering => new AcesParameters {
                    Inverted = aces.Inverted.Flag, Rendering = rendering, Tables = bind(new Table.Pass(new PixelPass.Kernel(new PixelKernel<AcesTables>(rendering), [], AcesColumns))),
                },
            }).Called(Named(aces))],
            eetf: static (_, eetf) => [Parameters.Of(new EetfParameters {
                Source = (float)eetf.Source.Nits.ToDouble(), Peak = (float)eetf.Peak.Nits.ToDouble(), Black = eetf.Black, KneeOffset = eetf.KneeOffset, Signal = eetf.Signal.Range.Parameters,
            }).Called(Named(eetf))],
            negativeDesaturation: static (_, desaturation) => [Parameters.Empty.Called(Named(desaturation))],
            pbrNeutral: static (_, neutral) => [Parameters.Empty.Called(Named(neutral))],
            photoreceptor: static (input, receptor) => [Parameters.Of(bind => new PhotoreceptorParameters {
                Intensity = receptor.Intensity, HasContrast = receptor.Contrast.IsSome.Flag, Contrast = receptor.Contrast.IfNone(0f), Light = receptor.Light, Chromatic = receptor.Chromatic,
                Luminance = receptor.Working.Luminance, LogMean = Read(receptor, FrameStatistic.LogMean, input, bind), LogMaximum = Read(receptor, FrameStatistic.LogMaximum, input, bind),
                LogMinimum = Read(receptor, FrameStatistic.LogMinimum, input, bind), MeanColor = Read(receptor, FrameStatistic.MeanColor, input, bind),
            }).Called(Named(receptor))],
            film: static (_, film) => [Parameters.Of(new FilmParameters {
                PreExposure = film.Stock.PreExposure, PreFilter = film.Stock.PreFilter, Scale = film.Stock.Scale, Rotation = film.Stock.Rotation, Multiplier = film.Stock.Multiplier,
                LogRange = film.Stock.LogRange, Toe = film.Stock.Toe, Shoulder = film.Stock.Shoulder, NegativeExposure = film.Stock.NegativeExposure,
                NegativeDensity = film.Stock.NegativeDensity, Backlight = film.Stock.Backlight, PrintExposure = film.Stock.PrintExposure, PrintDensity = film.Stock.PrintDensity,
                HasBlackPoint = film.Stock.BlackPoint.IsSome.Flag, BlackPoint = film.Stock.BlackPoint.IfNone(0f), PostFilter = film.Stock.PostFilter, Weights = film.Stock.Weights,
                MidtoneSaturation = film.Stock.MidtoneSaturation, MidtoneWindow = film.Stock.MidtoneWindow, Extension = film.Extension, Back = film.Back,
            }).Called(Named(film))],
            sequence: static (input, sequence) => sequence.Steps.Bind(step => Color(step, input)));

    internal static Parameters Transferred(Transfer function, bool inverted) =>
        function.Switch(new TransferParameters { Inverted = inverted.Flag },
            linear: static (transfer, _) => Parameters.Of(transfer),
            gamma: static (transfer, gamma) => Parameters.Of(new TransferGammaParameters { Transfer = transfer, Exponent = gamma.Exponent, Offset = gamma.Offset }),
            pq: static (transfer, pq) => Parameters.Of(new TransferPqParameters { Transfer = transfer, Range = pq.Range.Parameters }),
            hlg: static (transfer, hlg) => Parameters.Of(new TransferHlgParameters { Transfer = transfer, Range = hlg.Range.Parameters, Luminance = Gamut.Rec2020.Luminance }),
            acesCc: static (transfer, _) => Parameters.Of(transfer),
            log: static (transfer, log) => Parameters.Of(log.Lower.Match(
                Some: lower => lower.Switch(new TransferLogParameters { Transfer = transfer, Curve = log.Curve.Parameters, HasLower = true.Flag, Lower = lower.Code },
                    logarithmic: static (parameters, logarithmic) => parameters with { Joint = logarithmic.Joint, Below = logarithmic.Curve.Parameters },
                    power: static (parameters, power) => parameters with { Joint = power.Joint, Scale = power.Scale, Shift = power.Shift, Exponent = power.Exponent }),
                None: () => new TransferLogParameters { Transfer = transfer, Curve = log.Curve.Parameters })));

    // --- [POSITIONAL]

    internal static Call Positional(PositionalOperation operation) =>
        operation.Switch(
            pull: static pull => pull.Field.Switch(pull,
                illumination: static (owner, illumination) => Parameters.Of(bind => new PullIlluminationParameters { Pull = Pulled(owner, bind), Lens = illumination.Lens.Parameters }),
                coverage: static (owner, coverage) => Fielded(Postfix(coverage.Field, Matrix3x2.Identity),
                    program => Parameters.Of(bind => new PullCoverageParameters { Pull = Pulled(owner, bind), Program = program, Band = coverage.Band }))).Called(Named(pull, pull.Field)),
            matte: static matte => Parameters.Of(bind => new MatteParameters { Table = bind(new Table.Pass(matte.Table)) }).Called(Named(matte)),
            worldPosition: static world => Parameters.Of(new WorldPositionParameters { Camera = world.Camera.Parameters, Axes = world.Axes }).Called(Named(world)),
            photonNoise: static noise => Parameters.Of(new PhotonNoiseParameters {
                Shot = noise.Shot, Read = noise.Read, Mix = noise.Mix, Luminance = noise.Working.Luminance, Seed = noise.Seed.Parameters,
            }).Called(Named(noise)),
            grain: static grain => Parameters.Of(bind => new GrainParameters {
                Draws = bind(new Table.Pass(grain.Draws)), Mix = grain.Mix, Bias = grain.Bias, Luminance = grain.Working.Luminance, Shadows = grain.Bands.Shadows, Midtones = grain.Bands.Midtones,
                Highlights = grain.Bands.Highlights, Edge = grain.Bands.Edge, Span = grain.Bands.Span, Width = grain.Bands.Width, Exposure = grain.Bands.Exposure,
            }).Called(Named(grain)),
            sharpen: static sharpen => Parameters.Of(bind => new SharpenParameters {
                Laplacian = bind(new Table.Pass(sharpen.Laplacian)), Rise = bind(new Table.Pass(sharpen.Rise)), Amount = sharpen.Amount, Scale = sharpen.Scale,
            }).Called(Named(sharpen)),
            brightPass: static bright => Parameters.Of(new BrightPassParameters { Threshold = bright.Threshold, Knee = bright.Knee }).Called(Named(bright)),
            raster: static raster => Parameters.Of(new RasterParameters {
                Lines = raster.Lines, Interlaced = raster.Interlaced.Flag, Count = raster.Count, Beam = raster.Beam,
                Mask = new PhosphorMaskParameters { Gap = raster.Mask.Gap, Period = raster.Mask.Period }, Pitch = (float)raster.Pitch, Strength = raster.Strength,
                Depth = (float)raster.Depth,
            }).Called(Named(raster)),
            snow: static snow => Parameters.Of(new SnowParameters {
                Lines = snow.Lines, Length = (float)snow.Length, Amount = snow.Amount, Density = snow.Density, Hum = snow.Hum, HumPhase = (float)snow.HumPhase, Luma = snow.Luma,
                Seed = snow.Seed.Parameters,
            }).Called(Named(snow)),
            crossColor: static cross => Parameters.Of(bind => new CrossColorParameters {
                Lowpass = bind(new Table.Pass(cross.Lowpass)), Subcarrier = (float)cross.Standard.Subcarrier,
                Phase = (float)double.Ieee754Remainder(cross.Standard.Cycles * (cross.Count * cross.Standard.Lines), 1d), Advance = (float)double.Ieee754Remainder(cross.Standard.Cycles, 1d),
                Lines = cross.Lines, Alternates = cross.Standard.Alternates.Flag, Odd = long.IsOddInteger(cross.Count * cross.Standard.Lines).Flag, Amount = cross.Amount,
            }).Called(Named(cross)),
            channels: static channels => Parameters.Of(bind => new ChannelsParameters {
                Source = bind(new Table.Pass(channels.Source)), Red = channels.Red.Code, Green = channels.Green.Code, Blue = channels.Blue.Code, Alpha = channels.Alpha.Code,
            }).Called(Named(channels)),
            opaque: static opaque => Parameters.Empty.Called(Named(opaque)),
            unpremultiply: static unpremultiply => Parameters.Empty.Called(Named(unpremultiply)),
            premultiply: static premultiply => Parameters.Empty.Called(Named(premultiply)),
            edgeSource: static edge => edge.Source.Switch(
                color: static _ => Parameters.Empty,
                hue: static _ => Parameters.Empty,
                saturation: static _ => Parameters.Empty,
                value: static _ => Parameters.Empty,
                alpha: static _ => Parameters.Empty,
                luma: static luma => Parameters.Of(new EdgeSourceLumaParameters { Luminance = luma.Working.Luminance })).Called(Named(edge, edge.Source)),
            bokehDepth: static depth => Parameters.Of(new BokehDepthParameters {
                Lens = depth.Lens.Parameters, FocalLength = (float)depth.Focus.FocalLength.Meters.ToDouble(), FocusDistance = (float)depth.Focus.FocusDistance.Meters.ToDouble(),
                FNumber = (float)depth.Focus.FNumber, Cap = (float)depth.Cap,
            }).Called(Named(depth)),
            reciprocal: static reciprocal => Parameters.Empty.Called(Named(reciprocal)));

    // --- [KERNELS]

    internal static Call Kernel(PixelKernel kernel) => new(kernel.Library, kernel.Entry, new Parameters([.. kernel.Parameters.Span], [])) { Taps = kernel.Taps };

    // --- [QUANTIZATION]

    internal static Call Uniform(QuantizationScheme.Uniform uniform) =>
        uniform.Method.Pattern.Match(
            Left: thresholds => Parameters.Of(bind => new UniformParameters { MaxCode = uniform.Levels.MaxCode, Amount = uniform.Amount, Dither = Thresholded(thresholds, bind) })
                .Called(Named(uniform, thresholds)),
            Right: diffusion => Parameters.Of(bind => new UniformParameters { MaxCode = uniform.Levels.MaxCode, Amount = uniform.Amount, Dither = Diffused(diffusion, bind) })
                .Called(Named(uniform, diffusion)) with { Taps = diffusion.Weights.Length, Wavefront = diffusion.Weights.Width });

    internal static Call Posterized(QuantizationScheme.Posterized posterized) =>
        Parameters.Of(bind => new PosterizedParameters {
            MaxCode = posterized.Levels.MaxCode, Amount = posterized.Amount, PreserveHue = posterized.PreserveHue, Cell = posterized.Cell,
            Thresholds = Thresholded(ThresholdMap.Bayer8, bind).Thresholds,
        }).Called(Named(posterized));

    internal static Option<Call> Palette(QuantizationScheme.Palette palette) =>
        palette.Strength is 0f
            ? None
            : palette.Method.Pattern.Match(
                Left: thresholds => Some(thresholds).Filter(static map => map is not ThresholdMap.Rounding)
                    .Map(map => Parameters.Of(bind => new PaletteParameters { Strength = palette.Strength, Dither = Thresholded(map, bind) }).Called(Named(palette, map))),
                Right: diffusion => Some(Parameters.Of(bind => new PaletteParameters { Strength = palette.Strength, Dither = Diffused(diffusion, bind) }).Called(Named(palette, diffusion)) with {
                    Taps = diffusion.Weights.Length,
                    Wavefront = diffusion.Weights.Width,
                }));

    private const long JpegGenerationTaps = 576L;

    internal static Call Jpeg(QuantizationScheme.Jpeg jpeg) =>
        Parameters.Of(new JpegParameters {
            Quality = jpeg.Codec.Quality, Color = jpeg.Codec.Color.Code, Generations = jpeg.Generations, HasCoded = jpeg.Coded.IsSome.Flag,
            Width = (uint)jpeg.Coded.Map(static coded => coded.Width).IfNone(0), Height = (uint)jpeg.Coded.Map(static coded => coded.Height).IfNone(0),
        }).Called(Named(jpeg)) with { Taps = JpegGenerationTaps * long.Max(jpeg.Generations, 1) };

    // --- [COMPOSITING]

    internal static Call Composited(PixelPass.Composited composited) =>
        composited.Compositing.Masks.Fold(
                Parameters.Of(new CompositedParameters {
                    Mode = composited.Compositing.Mode.Code, Opacity = composited.Compositing.Opacity, Alpha = composited.Compositing.Alpha.Code(),
                    Masks = (uint)composited.Compositing.Masks.Count,
                }),
                static (parameters, mask) => parameters.Record(Parameters.Of(bind => mask.Key.Switch(
                    new MaskParameters {
                        Operation = mask.Operation.Code, Inverted = mask.Inverted.Flag, Key = mask.Key.Code,
                        Matte = mask.Matte.Map(matte => bind(new Table.Pass(matte))).IfNone(new TableTexture()),
                    },
                    alpha: static (keyed, _) => keyed,
                    lightness: static (keyed, lightness) => keyed with { Luminance = lightness.Working.Luminance },
                    luminance: static (keyed, luminance) => keyed with { Luminance = luminance.Working.Luminance, Levels = new Vector2(luminance.Levels.Low, luminance.Levels.High) },
                    clipping: static (keyed, clipping) => keyed with { Levels = new Vector2(clipping.Levels.Low, clipping.Levels.High) }))))
            .Called(Named(composited)) with { Taps = 1L + composited.Compositing.Masks.Count };

    // --- [WARPING]

    internal static Call Warped(PixelPass.Warped warped) =>
        warped.Samples.Fold(
                Parameters.Of(new WarpedParameters { Samples = (uint)warped.Samples.Count }),
                static (parameters, sample) => parameters.Record(Mapped(Parameters.Of(new WarpSampleParameters { Gains = sample.Gains }), sample.Map)))
            .Called(Named(warped)) with { Taps = warped.Samples.Fold(0L, static (taps, sample) => taps + Taps(sample.Map) + Window(sample.Map.Sampling)) };

    private static long Taps(CoordinateMap map) =>
        map.Switch(
            stMap: static _ => 4L,
            offsets: static offsets => Window(offsets.Sampling),
            gradient: static gradient => (gradient.Plane.IsSome ? 9L : 8L) * Window(gradient.Sampling),
            composed: static composed => Taps(composed.First) + Taps(composed.Second),
            planar: static _ => 1L,
            reprojection: static _ => 1L,
            displacement: static displacement => displacement.Field is Displacement.Wave wave ? long.Max(wave.Count, 1) : 1L,
            polar: static _ => 1L,
            shaken: static _ => 1L);

    private static long Window(Sampling sampling) => long.Max(1L, 4L * sampling.Reach * sampling.Reach);

    private static Parameters Mapped(Parameters parameters, CoordinateMap map) =>
        map.Switch((Parameters: parameters, Map: new MapParameters { Kind = map.Code, Sampling = map.Sampling.Code, Across = map.Wrap.Across.Code, Down = map.Wrap.Down.Code, Reach = map.Sampling.Reach }),
            stMap: static (state, st) => state.Parameters.Record(Parameters.Of(bind => new STMapMapParameters { Map = state.Map, Coordinates = bind(new Table.Pass(st.Coordinates)) })),
            offsets: static (state, offsets) => state.Parameters.Record(Parameters.Of(bind => new OffsetsMapParameters { Map = state.Map, Plane = bind(new Table.Pass(offsets.Plane)), Gain = offsets.Gain })),
            gradient: static (state, gradient) => state.Parameters.Record(Parameters.Of(bind => new GradientMapParameters {
                Map = state.Map, Height = bind(new Table.Pass(gradient.Height)), Gain = gradient.Gain,
                Plane = gradient.Plane.Map(plane => bind(new Table.Pass(plane))).IfNone(new TableTexture()),
            })),
            composed: static (state, composed) => Mapped(Mapped(state.Parameters, composed.Second), composed.First),
            planar: static (state, planar) => state.Parameters.Record(Parameters.Of(new PlanarMapParameters { Map = state.Map, Homography = planar.Homography })),
            reprojection: static (state, reprojection) => state.Parameters.Record(Parameters.Of(bind => new ReprojectionMapParameters {
                Map = state.Map, Output = reprojection.Output.Parameters, Input = reprojection.Input.Parameters, Turn = reprojection.Turn,
                OutputWindow = Window(reprojection.Output, bind), InputWindow = Window(reprojection.Input, bind),
            })),
            displacement: static (state, displacement) => state.Parameters.Record(
                Parameters.Of(new DisplacementMapParameters { Map = state.Map, Center = displacement.Center, Field = displacement.Field.Code }).Record(Displaced(displacement.Field))),
            polar: static (state, polar) => state.Parameters.Record(Parameters.Of(new PolarMapParameters { Map = state.Map, Inverse = polar.Inverse.Flag, Center = polar.Center })),
            shaken: static (state, shaken) => state.Parameters.Record(Parameters.Of(new ShakenMapParameters {
                Map = state.Map,
                Shake = new PoseShakeParameters {
                    Rate = shaken.Shake.Rate, Amplitude = shaken.Shake.Amplitude, Rotation = shaken.Shake.Rotation, Zoom = shaken.Shake.Zoom, Octaves = shaken.Shake.Octaves.Parameters,
                    Seed = shaken.Shake.Seed.Parameters,
                },
                Time = shaken.Time, Motion = shaken.Motion, Placed = shaken.Placed,
            })));

    private static TableTexture Window(Projection lens, Func<Table, TableTexture> bind) =>
        lens is Projection.Fitted fitted
            ? bind(new Table.Pass(new PixelPass.Filtered(
                new PixelPass.Kernel(
                    new PixelKernel<FittedEdges>(new FittedEdges { Lens = fitted.Distorted.Parameters }), [],
                    PixelExtent.Validated(int.Max(fitted.Extent.Width, fitted.Extent.Height) + 1, 4).ThrowIfFail()),
                new ImageFilter.RowMinimum())))
            : default;

    private static Parameters Displaced(Displacement field) =>
        field.Switch(
            twirl: static twirl => Parameters.Of(new TwirlParameters { Angle = twirl.Angle, Radius = twirl.Radius, Falloff = twirl.Falloff, Arms = twirl.Arms, ArmOffset = twirl.ArmOffset }),
            bulge: static bulge => Parameters.Of(new BulgeParameters { Amount = bulge.Amount, Axes = bulge.Axes, Radius = bulge.Radius }),
            wave: static wave => Parameters.Of(new WaveParameters {
                Profile = wave.Profile.Code, Count = wave.Count, Wavelength = new Vector2(wave.Wavelength.Low, wave.Wavelength.High),
                Amplitude = new Vector2(wave.Amplitude.Low, wave.Amplitude.High), Amount = wave.Amount, Direction = wave.Direction, Spread = wave.Spread, Shift = wave.Shift,
                HasRings = wave.Rings.IsSome.Flag, Turn = wave.Rings.Map(static ring => (float)ring.Turn.Radians).IfNone(0f),
                Radius = wave.Rings.Map(static ring => (float)ring.Radius).IfNone(0f), Seed = wave.Seed.Parameters,
            }),
            turbulence: static turbulence => Parameters.Of(new TurbulenceParameters { Source = turbulence.Source.Parameters(turbulence.Time), Amount = turbulence.Amount, Seed = turbulence.Seed.Parameters }),
            kaleidoscope: static kaleidoscope => Parameters.Of(new KaleidoscopeParameters { Count = kaleidoscope.Count, Rotation = kaleidoscope.Rotation, Zoom = kaleidoscope.Zoom }));

    // --- [GENERATED]

    internal static Option<Call> Generated(ProceduralField field) =>
        field.Switch(
            normals: static normals => Parameters.Of(new NormalsParameters { Seed = normals.Seed.Parameters, HasLines = normals.Lines.IsSome.Flag, Lines = normals.Lines.IfNone(0) }).Called(Named(normals)),
            tiled: static tiled => Parameters.Of(bind => new TiledParameters {
                Tile = bind(new Table.Pass(tiled.Tile)), Frame = tiled.Frame, HasSeed = tiled.Seed.IsSome.Flag, Seed = tiled.Seed.Map(static seed => seed.Parameters).IfNone(new SeedParameters()),
            }).Called(Named(tiled)),
            spectral: static _ => None,
            distance: static distance => Postfix(distance.Field, distance.Frame) switch {
                var steps => Fielded(steps, static program => Parameters.Of(program)).Called(Named(distance)) with { Taps = steps.Count },
            },
            focus: static focus => Postfix(focus.Region, focus.Frame) switch {
                var steps => Fielded(steps, program => Parameters.Of(new FocusParameters { Program = program, Feather = focus.Feather, Power = focus.Power, Cap = focus.Cap }))
                    .Called(Named(focus)) with { Taps = steps.Count },
            },
            spread: static spread => spread.Function.Switch<ProceduralField.Spread, Option<Call>>(spread,
                veiling: static (_, _) => None,
                diffraction: static (_, _) => None,
                bokeh: static (owner, bokeh) => Parameters.Of(new SpreadBokehParameters { Iris = bokeh.Iris.Parameters, Fringe = (float)bokeh.Fringe, Radii = bokeh.Radii }).Called(Named(owner, bokeh))),
            surface: static surface => surface.Glass.Switch(new SurfaceParameters { Scale = surface.Scale, Time = surface.Time, Seed = surface.Seed.Parameters },
                raindrops: static (parameters, drops) => Parameters.Of(new SurfaceRaindropsParameters {
                    Surface = parameters, Density = drops.Density, Size = drops.Size, Variation = drops.Variation, Softness = drops.Softness, Lens = drops.Lens, Trails = drops.Trails,
                    Direction = (float)drops.Direction.Radians, Fall = drops.Fall,
                }),
                blocks: static (parameters, _) => Parameters.Of(parameters),
                canvas: static (parameters, _) => Parameters.Of(parameters),
                frosted: static (parameters, frosted) => Parameters.Of(new SurfaceFrostedParameters { Surface = parameters, Octaves = frosted.Octaves.Parameters }),
                tinyLens: static (parameters, _) => Parameters.Of(parameters)).Called(Named(surface, surface.Glass)),
            glyphs: static _ => None,
            noise: static noise => Parameters.Of(new NoiseParameters { Source = noise.Source.Parameters(noise.Time), Frame = noise.Frame, Seed = noise.Seed.Parameters }).Called(Named(noise)),
            stMap: static stMap => Parameters.Of(new STMapParameters { Width = (uint)stMap.Source.Width, Height = (uint)stMap.Source.Height }).Record(Mapped(Parameters.Empty, stMap.Map))
                .Called(Named(stMap)));

    // --- [TABLES]

    private static readonly ConditionalWeakTable<ColorRamp, PixelPass> Ramps = [];
    private static readonly PixelExtent Texel = PixelExtent.Validated(1, 1).ThrowIfFail();
    private static readonly PixelExtent AcesColumns = PixelExtent.Validated(AcesHues + AcesWraps, AcesRows).ThrowIfFail();

    private const int AcesHues = 360;
    private const int AcesWraps = 3;
    private const int AcesRows = 3;

    internal static PixelPass Lit(SignalLight light) =>
        new PixelPass.Point(new PixelPass.Kernel(new PixelKernel<SignalColor>(new SignalColor { Color = new Vector4(light.Linear.AsVector3(), 1f) }), [], Texel), light.Encoding);

    internal static Seq<PixelPass> Lights(ImageFilter filter) =>
        filter.Switch(
            gaussian: static _ => [],
            separable: static _ => [],
            convolution: static _ => [],
            box: static _ => [],
            integral: static _ => [],
            laplacian: static _ => [],
            dilate: static _ => [],
            scale: static _ => [],
            transpose: static _ => [],
            cumulativeSum: static _ => [],
            rowMinimum: static _ => [],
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

    private static Table.Texels Texels(ReadOnlyMemory2D<float> values) =>
        new([.. values.Span.ToArray().Cast<float>().Select(static value => new Vector4(value, 0f, 0f, 0f))], values.Width);

    private static PixelPass Colors(ColorRamp ramp) =>
        Ramps.GetValue(ramp, static held =>
            PixelFrame.Row([.. held.Samples.Select(static sample => new Vector4(sample.AsVector3(), 1f))]).Map(static PixelPass (frame) => new PixelPass.Data(new ImageSource.Frame(frame))).ThrowIfFail());

    private static Table.Texels Zones(Seq<ToneZone> zones) =>
        Rows(zones.Bind(static zone => Seq(zone.Red, zone.Green, zone.Blue, zone.Master)).Map(static curve => curve.Switch(
            identity: static curve => Seq(new Vector4((float)curve.Code, 0f, 0f, 0f), Vector4.Zero) + Knots(None),
            forward: static forward => Seq(new Vector4((float)forward.Code, 0f, 0f, 0f), Vector4.Zero) + Knots(Some(forward.Knots)),
            inverse: static inverse => Seq(new Vector4((float)inverse.Code, inverse.Anchor, inverse.Gain, 0f), Vector4.Zero) + Knots(Some(inverse.Knots)),
            tailed: static tailed => Seq(new Vector4((float)tailed.Code, tailed.Below.Anchor, tailed.Below.Gain, 0f), new Vector4(tailed.Start, tailed.Quadratic, tailed.Linear, tailed.Constant))
                + Knots(Some(tailed.Below.Knots)))));

    private static Table.Texels Knotted(Seq<Option<CurveKnots>> curves) => Rows(curves.Map(Knots));

    private static Seq<Vector4> Knots(Option<CurveKnots> knots) =>
        knots.Match(
            Some: static curve => new Vector4(curve.X.Length, curve.Period.IfNone(0f), curve.Period.IsSome ? 1f : 0f, 0f)
                .Cons(toSeq(Range(0, curve.X.Length)).Map(knot => new Vector4(curve.X[knot], curve.Y[knot], curve.Slopes[knot], 0f))),
            None: static () => Seq(Vector4.Zero));

    private static Table.Texels Rows(Seq<Seq<Vector4>> rows) =>
        rows.Map(static row => row.Count).Max(1) switch {
            var width => new Table.Texels([.. rows.Bind(row => row + toSeq(Enumerable.Repeat(Vector4.Zero, width - row.Count)))], width),
        };

    // --- [PARAMETERS]

    private static MonotonicSpanParameters Spanned(Option<CurveInversion> inversion, int channel) =>
        inversion.Map(held => held.Channels[channel]).Map(static span => new MonotonicSpanParameters { Rising = span.Rising.Flag, Start = span.Start, End = span.End }).IfNone(new MonotonicSpanParameters());

    private static Vector4 Wheel(GradingRgbm wheel) => new(wheel.Red, wheel.Green, wheel.Blue, wheel.Master);

    private static PullParameters Pulled(PositionalOperation.Pull pull, Func<Table, TableTexture> bind) => new() { Color = bind(new Table.Pass(Lit(pull.Color))), Alpha = pull.Color.Linear.W };

    private static DitherParameters Thresholded(ThresholdMap thresholds, Func<Table, TableTexture> bind) =>
        new() {
            Thresholds = thresholds.Switch(bind,
                rounding: static (_, _) => new TableTexture(),
                ordered: static (bound, ordered) => bound(Texels(ordered.Thresholds)),
                whiteNoise: static (_, _) => new TableTexture(),
                blueNoise: static (bound, _) => bound(new Table.Pass(ThresholdMap.BlueNoise.Texture))),
        };

    private static DitherParameters Diffused(DiffusionKernel diffusion, Func<Table, TableTexture> bind) => new() { Weights = bind(Texels(diffusion.Weights)), Offset = diffusion.Offset };

    private static TableTexture Read(ColorTransform.Photoreceptor receptor, FrameStatistic statistic, PixelPass input, Func<Table, TableTexture> bind) =>
        receptor.Statistics.Find(read => ReferenceEquals(read, statistic)).Map(read => bind(Statistic(input, read, receptor.Working))).IfNone(new TableTexture());

    private static Parameters Shaped(ColorTransform.ToneCurve curve, PixelPass input) =>
        curve.Shape.Switch((ToneCurve: new ToneCurveParameters { PreserveHue = curve.PreserveHue }, Input: input),
            sigmoid: static (state, sigmoid) => Parameters.Of(new ToneCurveSigmoidParameters {
                ToneCurve = state.ToneCurve, White = sigmoid.White, Offset = sigmoid.Offset, Exponent = sigmoid.Exponent, Skew = sigmoid.Skew, MiddleGray = Metering.MiddleGray,
            }),
            segmented: static (state, segmented) => Parameters.Of(new ToneCurveSegmentedParameters {
                ToneCurve = state.ToneCurve, Toe = segmented.Toe, Shoulder = segmented.Shoulder, End = segmented.End, Top = segmented.Top, Gamma = segmented.Gamma, White = segmented.White,
            }),
            drago: static (state, drago) => Parameters.Of(bind => new ToneCurveDragoParameters {
                ToneCurve = state.ToneCurve, Bias = drago.Bias, White = Leveled(drago.White, state.Input, bind), Scale = drago.Scale,
            }),
            reinhard: static (state, _) => Parameters.Of(state.ToneCurve),
            reinhardExtended: static (state, extended) => Parameters.Of(bind => new ToneCurveReinhardExtendedParameters { ToneCurve = state.ToneCurve, White = Leveled(extended.White, state.Input, bind) }),
            hable: static (state, hable) => Parameters.Of(bind => new ToneCurveHableParameters {
                ToneCurve = state.ToneCurve, A = hable.A, B = hable.B, C = hable.C, D = hable.D, E = hable.E, F = hable.F, White = Leveled(hable.White, state.Input, bind),
            }));

    private static WhiteLevelParameters Leveled(WhiteLevel level, PixelPass input, Func<Table, TableTexture> bind) =>
        level.Switch((Input: input, Bind: bind),
            @fixed: static (_, held) => new WhiteLevelParameters { Value = held.Value },
            measured: static (state, measured) => new WhiteLevelParameters { Statistic = state.Bind(Statistic(state.Input, measured.Statistic, measured.Working)) });

    private static Table.Pass Statistic(PixelPass input, FrameStatistic statistic, Gamut working) => new(new PixelPass.Measured(input, new Measurement.Luminance(statistic, working)));

    // --- [FIELDS]

    private static Parameters Fielded(Seq<(FieldInstructionParameters Instruction, int Change)> program, Func<FieldProgramParameters, Parameters> record) =>
        Need(program) switch {
            var depth => program.Fold(
                record(new FieldProgramParameters {
                    Count = (uint)program.Count,
                    Depth = (uint)Fault.Unless(depth <= (int)FieldLimit.Stack, MetalReason.Overflow, (depth, FieldLimit.Stack)).Map(_ => depth).ThrowIfFail(),
                }),
                static (parameters, step) => parameters.Record(Parameters.Of(step.Instruction))),
        };

    private static int Need(Seq<(FieldInstructionParameters Instruction, int Change)> program) => program.Scan(0, static (depth, step) => depth + step.Change).Max(0);

    private static Seq<(FieldInstructionParameters Instruction, int Change)> Joined(
        Seq<(FieldInstructionParameters Instruction, int Change)> first, Seq<(FieldInstructionParameters Instruction, int Change)> second, bool commutes) =>
        commutes && Need(second) > Need(first) ? second + first : first + second;

    private static Seq<(FieldInstructionParameters Instruction, int Change)> Postfix(DistanceField field, Matrix3x2 frame) =>
        field.Switch(frame,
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
                Postfix(placed.Field, frame * Matrix3x2.CreateTranslation(-placed.Center) * Matrix3x2.CreateRotation(-(float)placed.Rotation.Radians)),
            inverted: static (frame, inverted) => Postfix(inverted.Field, frame).Add(Operator(inverted, 0f, 0)),
            union: static (frame, union) => Joined(Postfix(union.First, frame), Postfix(union.Second, frame), commutes: true).Add(Operator(union, union.Smoothing, -1)),
            difference: static (frame, difference) => Joined(Postfix(difference.First, frame), Postfix(difference.Second, frame), commutes: false).Add(Operator(difference, difference.Smoothing, -1)),
            intersection: static (frame, intersection) => Joined(Postfix(intersection.First, frame), Postfix(intersection.Second, frame), commutes: true).Add(Operator(intersection, intersection.Smoothing, -1)),
            morph: static (frame, morph) => Joined(Postfix(morph.First, frame), Postfix(morph.Second, frame), commutes: false).Add(Operator(morph, morph.Progress, -1)));

    private static (FieldInstructionParameters Instruction, int Change) Leaf(DistanceField node, Matrix3x2 frame, Vector4 first, Vector4 second) =>
        (new FieldInstructionParameters { Code = node.Code, Frame = frame, First = first, Second = second }, 1);

    private static (FieldInstructionParameters Instruction, int Change) Operator(DistanceField node, float value, int change) =>
        (new FieldInstructionParameters { Code = node.Code, Frame = Matrix3x2.Identity, First = new Vector4(value, 0f, 0f, 0f) }, change);

    // --- [CODES]

    internal static string Named(object value) => JsonNamingPolicy.SnakeCaseLower.ConvertName(value.GetType().Name);

    internal static string Named(object value, object variant) => $"{Named(value)}_{Named(variant)}";
}
