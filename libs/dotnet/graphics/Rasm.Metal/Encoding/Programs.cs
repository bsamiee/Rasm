using System.Buffers.Binary;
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

namespace Rasm.Metal.Encoding;

// --- [MODELS] --------------------------------------------------------------------------

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Table {
    public sealed record Pass(PixelPass Source) : Table;
    public sealed record Texels(ImmutableArray<Vector4> Values, int Width) : Table;
    public sealed record Lattice(Lut3D Values) : Table;
    public sealed record Curve(Lut1D Values) : Table;
}

public sealed record Binding(int Offset, Table Source);

public sealed record Terms(ImmutableArray<byte> Bytes, Seq<Binding> Bindings) {
    internal static readonly int Span = Unsafe.SizeOf<StepHeader>();

    public static Terms Empty { get; } = new([], []);

    public static Terms Of<T>(T value) where T : unmanaged => Of(_ => value);

    public static Terms Of<T>(Func<Func<Table, TableTexture>, T> written) where T : unmanaged {
        Seq<Table> tables = [];
        T value = written(table => {
            tables = tables.Add(table);
            return new TableTexture { Handle = (ulong)tables.Count };
        });
        ImmutableArray<byte> bytes = [.. MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value))];
        return new Terms(bytes, Slots<T>.Offsets
            .Map(offset => (Offset: offset, Handle: BinaryPrimitives.ReadUInt64LittleEndian(bytes.AsSpan(offset..))))
            .Filter(static slot => slot.Handle is not 0)
            .Map(slot => new Binding(slot.Offset, tables[(int)slot.Handle - 1])));
    }

    public Terms Record(Terms content) =>
        (Aligned(Span), content.Aligned(Span)) switch {
            var (at, body) => new Terms(
                at.Bytes.AddRange(Of(new StepHeader { Stride = (uint)(Span + body.Bytes.Length) }).Bytes).AddRange(body.Bytes),
                at.Bindings + body.Bindings.Map(binding => binding with { Offset = binding.Offset + at.Bytes.Length + Span })),
        };

    public Call Called(string function) => new(typeof(Call).Assembly, function, Aligned(Span));

    private Terms Aligned(int alignment) =>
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

public sealed record Call(Assembly Library, string Function, Terms Terms) {
    public long Taps { get; init; } = 1L;
    public Option<int> Wavefront { get; init; }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Programs(IMTLDevice device) {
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
        from stitched in Refused(device.CreateLibrary(new MTLStitchedLibraryDescriptor { FunctionGraphs = new MTLFunctionStitchingGraph[] { Graph(functions) }, Functions = [.. linked] }, out NSError? error), error, functions)
        from run in Function(stitched, RunFunction)
        from program in Function(library, ProgramKernel)
        from pipeline in Refused(
            device.CreateComputePipelineState(new MTLComputePipelineDescriptor { ComputeFunction = program, LinkedFunctions = Linked(run) }, MTLPipelineOption.None, out MTLComputePipelineReflection _, out NSError pipelineError),
            pipelineError, functions)
        select pipeline;

    private static MTLLinkedFunctions Linked(IMTLFunction run) {
        MTLLinkedFunctions linked = MTLLinkedFunctions.Create();
        linked.PrivateFunctions = new IMTLFunction[] { run };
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Calls {

    // --- [ALPHA]

    internal static Call Unpremultiply { get; } = Positional(new PositionalOperation.Unpremultiply());

    internal static Call Premultiply { get; } = Positional(new PositionalOperation.Premultiply());

    // --- [COLOR]

    public static Seq<Call> Color(ColorTransform transform, PixelPass input) =>
        transform.Switch(input,
            cube: static (_, cube) => [Terms.Of(bind => new CubeTerms {
                Interpolation = cube.Interpolation.Code(), Size = (uint)cube.Lattice.Size, DomainMinimum = cube.Lattice.DomainMinimum, DomainMaximum = cube.Lattice.DomainMaximum,
                Lattice = bind(new Table.Lattice(cube.Lattice)),
            }).Called(Named(cube))],
            channelCurve: static (_, curve) => [Terms.Of(bind => new ChannelCurveTerms {
                DomainMinimum = curve.Table.DomainMinimum, DomainMaximum = curve.Table.DomainMaximum, Length = (uint)curve.Table.Length, HalfDomain = curve.Table.HalfDomain.Flag,
                HueAdjust = curve.HueAdjust.Flag, Inverted = curve.Inversion.IsSome.Flag,
                Red = Spanned(curve.Inversion, 0), Green = Spanned(curve.Inversion, 1), Blue = Spanned(curve.Inversion, 2), Table = bind(new Table.Curve(curve.Table)),
            }).Called(Named(curve))],
            affine: static (_, affine) => [Terms.Of(new AffineTerms { Matrix = affine.Matrix }).Called(Named(affine))],
            range: static (_, range) => [Terms.Of(new RangeTerms {
                HasMinimum = range.Minimum.IsSome.Flag, Minimum = range.Minimum.Map(static bound => new Vector2(bound.In, bound.Out)).IfNone(Vector2.Zero),
                HasMaximum = range.Maximum.IsSome.Flag, Maximum = range.Maximum.Map(static bound => new Vector2(bound.In, bound.Out)).IfNone(Vector2.Zero), Clamps = range.Clamps.Flag,
            }).Called(Named(range))],
            log: static (_, log) => [Terms.Of(new LogTerms { Curve = log.Curve.Terms, Inverted = log.Inverted.Flag }).Called(Named(log))],
            exponent: static (_, exponent) => [Terms.Of(new ExponentTerms {
                MonCurve = exponent.Style.MonCurve.Flag, Mirror = exponent.Style.Mirror.Flag, PassThru = exponent.Style.PassThru.Flag, Forward = exponent.Style.Forward.Flag,
                Power = exponent.Power, Offset = exponent.Offset,
            }).Called(Named(exponent))],
            cdl: static (_, cdl) => [Terms.Of(new CdlTerms {
                Forward = cdl.Style.Forward.Flag, Clamps = cdl.Style.Clamps.Flag, Slope = cdl.Slope, Offset = cdl.Offset, Power = cdl.Power, Saturation = cdl.Saturation, Luma = CdlStyle.Luma,
            }).Called(Named(cdl))],
            transfer: static (_, transfer) => [Transferred(transfer.Function, transfer.Inverted).Called(Named(transfer, transfer.Function))],
            gamutCompression: static (_, compression) => [Terms.Of(new GamutCompressionTerms {
                Threshold = compression.Compression.Threshold, Limit = compression.Compression.Limit, Power = compression.Compression.Power, Inverted = compression.Inverted.Flag,
            }).Called(Named(compression))],
            primary: static (_, primary) => [Terms.Of(new PrimaryTerms {
                Offset = primary.Correction.Offset, Anchor = primary.Correction.Anchor, Scale = primary.Correction.Scale, Black = primary.Correction.Black, White = primary.Correction.White,
                Power = primary.Correction.Power, Luminance = primary.Working.Luminance, Saturation = primary.Correction.Saturation, Vibrance = primary.Correction.Vibrance,
                ClampBlack = primary.Correction.ClampBlack, ClampWhite = primary.Correction.ClampWhite,
            }).Called(Named(primary))],
            tone: static (_, tone) => [Terms.Of(bind => new ToneTerms { Style = tone.Style.Terms, Zones = bind(Zones(tone.Zones)) }).Called(Named(tone))],
            rgbCurve: static (_, curve) => [Terms.Of(bind => new RgbCurveTerms {
                Style = curve.Style.Terms, PreserveHue = curve.PreserveHue, Curves = bind(Knotted([Some(curve.Red), Some(curve.Green), Some(curve.Blue), Some(curve.Master)])),
            }).Called(Named(curve))],
            hueCurve: static (_, curve) => [Terms.Of(bind => new HueCurveTerms {
                Style = curve.Style.Terms, Luminance = curve.Working.Luminance, Curves = bind(Knotted(toSeq(HueCurveKind.Items.OrderBy(static kind => kind.Code)).Map(kind => curve.Curves.Find(kind)))),
            }).Called(Named(curve))],
            hueRange: static (_, range) => [Terms.Of(new HueRangeTerms {
                Center = range.Qualifier.Center, Width = range.Qualifier.Width, Softness = range.Qualifier.Softness, Style = range.Style.Terms, Luminance = range.Working.Luminance,
                Shift = range.Shift, Saturation = range.Saturation, Gain = range.Gain, Isolated = range.Isolated.Flag,
            }).Called(Named(range))],
            wheels: static (_, wheels) => [Terms.Of(new WheelsTerms {
                Global = Wheel(wheels.Controls.Global), Shadows = Wheel(wheels.Controls.Shadows), Midtones = Wheel(wheels.Controls.Midtones), Highlights = Wheel(wheels.Controls.Highlights),
                ShadowsEnd = wheels.Controls.ShadowsEnd, HighlightsStart = wheels.Controls.HighlightsStart, HighlightsWidth = wheels.Controls.HighlightsWidth, Luminance = wheels.Working.Luminance,
            }).Called(Named(wheels))],
            ramp: static (_, ramp) => [Terms.Of(bind => new RampTerms {
                Luminance = ramp.Working.Luminance, Offset = ramp.Colors.Sampling.Offset, Colors = bind(new Table.Pass(new PixelPass.Point(Colors(ramp.Colors), ramp.TableEncoding))),
                Opacity = bind(new Table.Texels([.. ramp.Colors.Samples.Select(static sample => new Vector4(sample.W, 0f, 0f, 0f))], ramp.Colors.Samples.Length)),
            }).Called(Named(ramp))],
            toneCurve: static (input, curve) => [Shaped(curve, input).Called(Named(curve, curve.Shape))],
            aces: static (_, aces) => [Terms.Of(bind => new AcesTables {
                ReachToCone = AcesRendering.ReachToCone, ReachFromCone = AcesRendering.ReachFromCone, LimitToCone = aces.Rendering.LimitToCone, LimitFromCone = aces.Rendering.LimitFromCone,
                Peak = (float)aces.Rendering.Peak.Nits.ToDouble(),
            } switch {
                var rendering => new AcesTerms {
                    Inverted = aces.Inverted.Flag, Rendering = rendering, Tables = bind(new Table.Pass(new PixelPass.Kernel(new PixelKernel<AcesTables>(rendering), [], AcesColumns))),
                },
            }).Called(Named(aces))],
            eetf: static (_, eetf) => [Terms.Of(new EetfTerms {
                Source = (float)eetf.Source.Nits.ToDouble(), Peak = (float)eetf.Peak.Nits.ToDouble(), Black = eetf.Black, KneeOffset = eetf.KneeOffset, Signal = eetf.Signal.Range.Terms,
            }).Called(Named(eetf))],
            negativeDesaturation: static (_, desaturation) => [Terms.Empty.Called(Named(desaturation))],
            pbrNeutral: static (_, neutral) => [Terms.Empty.Called(Named(neutral))],
            photoreceptor: static (input, receptor) => [Terms.Of(bind => new PhotoreceptorTerms {
                Intensity = receptor.Intensity, HasContrast = receptor.Contrast.IsSome.Flag, Contrast = receptor.Contrast.IfNone(0f), Light = receptor.Light, Chromatic = receptor.Chromatic,
                Luminance = receptor.Working.Luminance, LogMean = Read(receptor, FrameStatistic.LogMean, input, bind), LogMaximum = Read(receptor, FrameStatistic.LogMaximum, input, bind),
                LogMinimum = Read(receptor, FrameStatistic.LogMinimum, input, bind), MeanColor = Read(receptor, FrameStatistic.MeanColor, input, bind),
            }).Called(Named(receptor))],
            film: static (_, film) => [Terms.Of(new FilmTerms {
                PreExposure = film.Stock.PreExposure, PreFilter = film.Stock.PreFilter, Scale = film.Stock.Scale, Rotation = film.Stock.Rotation, Multiplier = film.Stock.Multiplier,
                LogRange = film.Stock.LogRange, Toe = film.Stock.Toe, Shoulder = film.Stock.Shoulder, NegativeExposure = film.Stock.NegativeExposure,
                NegativeDensity = film.Stock.NegativeDensity, Backlight = film.Stock.Backlight, PrintExposure = film.Stock.PrintExposure, PrintDensity = film.Stock.PrintDensity,
                HasBlackPoint = film.Stock.BlackPoint.IsSome.Flag, BlackPoint = film.Stock.BlackPoint.IfNone(0f), PostFilter = film.Stock.PostFilter, Weights = film.Stock.Weights,
                MidtoneSaturation = film.Stock.MidtoneSaturation, MidtoneWindow = film.Stock.MidtoneWindow, Extension = film.Extension, Back = film.Back,
            }).Called(Named(film))],
            sequence: static (input, sequence) => sequence.Steps.Bind(step => Color(step, input)));

    internal static Terms Transferred(Transfer function, bool inverted) =>
        function.Switch(new TransferTerms { Inverted = inverted.Flag },
            linear: static (transfer, _) => Terms.Of(transfer),
            gamma: static (transfer, gamma) => Terms.Of(new TransferGammaTerms { Transfer = transfer, Exponent = gamma.Exponent, Offset = gamma.Offset }),
            pq: static (transfer, pq) => Terms.Of(new TransferPqTerms { Transfer = transfer, Range = pq.Range.Terms }),
            hlg: static (transfer, hlg) => Terms.Of(new TransferHlgTerms { Transfer = transfer, Range = hlg.Range.Terms, Luminance = Gamut.Rec2020.Luminance }),
            acesCc: static (transfer, _) => Terms.Of(transfer),
            log: static (transfer, log) => Terms.Of(log.Lower.Match(
                Some: lower => lower.Switch(new TransferLogTerms { Transfer = transfer, Curve = log.Curve.Terms, HasLower = true.Flag, Lower = lower.Code },
                    logarithmic: static (terms, logarithmic) => terms with { Joint = logarithmic.Joint, Below = logarithmic.Curve.Terms },
                    power: static (terms, power) => terms with { Joint = power.Joint, Scale = power.Scale, Shift = power.Shift, Exponent = power.Exponent }),
                None: () => new TransferLogTerms { Transfer = transfer, Curve = log.Curve.Terms })));

    // --- [POSITIONAL]

    public static Call Positional(PositionalOperation operation) =>
        operation.Switch(
            pull: static pull => pull.Field.Switch(pull,
                illumination: static (owner, illumination) => Terms.Of(bind => new PullIlluminationTerms { Pull = Pulled(owner, bind), Lens = illumination.Lens.Terms }),
                coverage: static (owner, coverage) => Fielded(Postfix(coverage.Field, Matrix3x2.Identity),
                    program => Terms.Of(bind => new PullCoverageTerms { Pull = Pulled(owner, bind), Program = program, Band = coverage.Band }))).Called(Named(pull, pull.Field)),
            matte: static matte => Terms.Of(bind => new MatteTerms { Table = bind(new Table.Pass(matte.Table)) }).Called(Named(matte)),
            worldPosition: static world => Terms.Of(new WorldPositionTerms { Camera = world.Camera.Terms, Axes = world.Axes }).Called(Named(world)),
            photonNoise: static noise => Terms.Of(new PhotonNoiseTerms {
                Shot = noise.Shot, Read = noise.Read, Mix = noise.Mix, Luminance = noise.Working.Luminance, Seed = noise.Seed.Terms,
            }).Called(Named(noise)),
            grain: static grain => Terms.Of(bind => new GrainTerms {
                Draws = bind(new Table.Pass(grain.Draws)), Mix = grain.Mix, Bias = grain.Bias, Luminance = grain.Working.Luminance, Shadows = grain.Bands.Shadows, Midtones = grain.Bands.Midtones,
                Highlights = grain.Bands.Highlights, Edge = grain.Bands.Edge, Span = grain.Bands.Span, Width = grain.Bands.Width, Exposure = grain.Bands.Exposure,
            }).Called(Named(grain)),
            sharpen: static sharpen => Terms.Of(bind => new SharpenTerms {
                Laplacian = bind(new Table.Pass(sharpen.Laplacian)), Rise = bind(new Table.Pass(sharpen.Rise)), Amount = sharpen.Amount, Scale = sharpen.Scale,
            }).Called(Named(sharpen)),
            brightPass: static bright => Terms.Of(new BrightPassTerms { Threshold = bright.Threshold, Knee = bright.Knee }).Called(Named(bright)),
            raster: static raster => Terms.Of(new RasterTerms {
                Lines = raster.Lines, Interlaced = raster.Interlaced.Flag, Count = raster.Count, Beam = raster.Beam,
                Mask = new PhosphorMaskTerms { Gap = raster.Mask.Gap, Period = raster.Mask.Period }, Pitch = (float)raster.Pitch, Strength = raster.Strength,
                Depth = (float)raster.Depth,
            }).Called(Named(raster)),
            snow: static snow => Terms.Of(new SnowTerms {
                Lines = snow.Lines, Length = (float)snow.Length, Amount = snow.Amount, Density = snow.Density, Hum = snow.Hum, HumPhase = (float)snow.HumPhase, Luma = snow.Luma,
                Seed = snow.Seed.Terms,
            }).Called(Named(snow)),
            crossColor: static cross => Terms.Of(bind => new CrossColorTerms {
                Lowpass = bind(new Table.Pass(cross.Lowpass)), Subcarrier = (float)cross.Standard.Subcarrier,
                Phase = (float)double.Ieee754Remainder(cross.Standard.Cycles * (cross.Count * cross.Standard.Lines), 1d), Advance = (float)double.Ieee754Remainder(cross.Standard.Cycles, 1d),
                Lines = cross.Lines, Alternates = cross.Standard.Alternates.Flag, Odd = long.IsOddInteger(cross.Count * cross.Standard.Lines).Flag, Amount = cross.Amount,
            }).Called(Named(cross)),
            channels: static channels => Terms.Of(bind => new ChannelsTerms {
                Source = bind(new Table.Pass(channels.Source)), Red = channels.Red.Code, Green = channels.Green.Code, Blue = channels.Blue.Code, Alpha = channels.Alpha.Code,
            }).Called(Named(channels)),
            opaque: static opaque => Terms.Empty.Called(Named(opaque)),
            unpremultiply: static unpremultiply => Terms.Empty.Called(Named(unpremultiply)),
            premultiply: static premultiply => Terms.Empty.Called(Named(premultiply)),
            edgeSource: static edge => edge.Source.Switch(
                color: static _ => Terms.Empty,
                hue: static _ => Terms.Empty,
                saturation: static _ => Terms.Empty,
                value: static _ => Terms.Empty,
                alpha: static _ => Terms.Empty,
                luma: static luma => Terms.Of(new EdgeSourceLumaTerms { Luminance = luma.Working.Luminance })).Called(Named(edge, edge.Source)),
            bokehDepth: static depth => Terms.Of(new BokehDepthTerms {
                Lens = depth.Lens.Terms, FocalLength = (float)depth.Focus.FocalLength.Meters.ToDouble(), FocusDistance = (float)depth.Focus.FocusDistance.Meters.ToDouble(),
                FNumber = (float)depth.Focus.FNumber, Cap = (float)depth.Cap,
            }).Called(Named(depth)),
            reciprocal: static reciprocal => Terms.Empty.Called(Named(reciprocal)));

    // --- [KERNELS]

    internal static Call Kernel(PixelKernel kernel) => new(kernel.Library, kernel.Entry, new Terms([.. kernel.Parameters.Span], [])) { Taps = kernel.Taps };

    // --- [QUANTIZATION]

    public static Call Uniform(QuantizationScheme.Uniform uniform) =>
        uniform.Method.Pattern.Match(
            Left: thresholds => Terms.Of(bind => new UniformTerms { MaxCode = uniform.Levels.MaxCode, Amount = uniform.Amount, Dither = Thresholded(thresholds, bind) })
                .Called(Named(uniform, thresholds)),
            Right: diffusion => Terms.Of(bind => new UniformTerms { MaxCode = uniform.Levels.MaxCode, Amount = uniform.Amount, Dither = Diffused(diffusion, bind) })
                .Called(Named(uniform, diffusion)) with { Taps = diffusion.Weights.Length, Wavefront = diffusion.Weights.Width });

    public static Call Posterized(QuantizationScheme.Posterized posterized) =>
        Terms.Of(bind => new PosterizedTerms {
            MaxCode = posterized.Levels.MaxCode, Amount = posterized.Amount, PreserveHue = posterized.PreserveHue, Cell = posterized.Cell,
            Thresholds = Thresholded(ThresholdMap.Bayer8, bind).Thresholds,
        }).Called(Named(posterized));

    public static Option<Call> Palette(QuantizationScheme.Palette palette) =>
        palette.Strength is 0f
            ? None
            : palette.Method.Pattern.Match(
                Left: thresholds => Some(thresholds).Filter(static map => map is not ThresholdMap.Rounding)
                    .Map(map => Terms.Of(bind => new PaletteTerms { Strength = palette.Strength, Dither = Thresholded(map, bind) }).Called(Named(palette, map))),
                Right: diffusion => Some(Terms.Of(bind => new PaletteTerms { Strength = palette.Strength, Dither = Diffused(diffusion, bind) }).Called(Named(palette, diffusion)) with {
                    Taps = diffusion.Weights.Length,
                    Wavefront = diffusion.Weights.Width,
                }));

    private const long JpegGenerationTaps = 576L;

    public static Call Jpeg(QuantizationScheme.Jpeg jpeg) =>
        Terms.Of(new JpegTerms {
            Quality = jpeg.Codec.Quality, Color = jpeg.Codec.Color.Code, Generations = jpeg.Generations, HasCoded = jpeg.Coded.IsSome.Flag,
            Width = (uint)jpeg.Coded.Map(static coded => coded.Width).IfNone(0), Height = (uint)jpeg.Coded.Map(static coded => coded.Height).IfNone(0),
        }).Called(Named(jpeg)) with { Taps = JpegGenerationTaps * long.Max(jpeg.Generations, 1) };

    // --- [COMPOSITING]

    public static Call Composited(PixelPass.Composited composited) =>
        composited.Compositing.Masks.Fold(
                Terms.Of(new CompositedTerms {
                    Mode = composited.Compositing.Mode.Code, Opacity = composited.Compositing.Opacity, Alpha = composited.Compositing.Alpha.Code(),
                    Masks = (uint)composited.Compositing.Masks.Count,
                }),
                static (terms, mask) => terms.Record(Terms.Of(bind => mask.Key.Switch(
                    new MaskTerms {
                        Operation = mask.Operation.Code, Inverted = mask.Inverted.Flag, Key = mask.Key.Code,
                        Matte = mask.Matte.Map(matte => bind(new Table.Pass(matte))).IfNone(new TableTexture()),
                    },
                    alpha: static (keyed, _) => keyed,
                    lightness: static (keyed, lightness) => keyed with { Luminance = lightness.Working.Luminance },
                    luminance: static (keyed, luminance) => keyed with { Luminance = luminance.Working.Luminance, Levels = new Vector2(luminance.Levels.Low, luminance.Levels.High) },
                    clipping: static (keyed, clipping) => keyed with { Levels = new Vector2(clipping.Levels.Low, clipping.Levels.High) }))))
            .Called(Named(composited)) with { Taps = 1L + composited.Compositing.Masks.Count };

    // --- [WARPING]

    public static Call Warped(PixelPass.Warped warped) =>
        warped.Samples.Fold(
                Terms.Of(new WarpedTerms { Samples = (uint)warped.Samples.Count }),
                static (terms, sample) => terms.Record(Mapped(Terms.Of(new WarpSampleTerms { Gains = sample.Gains }), sample.Map)))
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

    private static Terms Mapped(Terms terms, CoordinateMap map) =>
        map.Switch((Terms: terms, Map: new MapTerms { Kind = map.Code, Sampling = map.Sampling.Code, Across = map.Wrap.Across.Code, Down = map.Wrap.Down.Code, Reach = map.Sampling.Reach }),
            stMap: static (state, st) => state.Terms.Record(Terms.Of(bind => new STMapMapTerms { Map = state.Map, Coordinates = bind(new Table.Pass(st.Coordinates)) })),
            offsets: static (state, offsets) => state.Terms.Record(Terms.Of(bind => new OffsetsMapTerms { Map = state.Map, Plane = bind(new Table.Pass(offsets.Plane)), Gain = offsets.Gain })),
            gradient: static (state, gradient) => state.Terms.Record(Terms.Of(bind => new GradientMapTerms {
                Map = state.Map, Height = bind(new Table.Pass(gradient.Height)), Gain = gradient.Gain,
                Plane = gradient.Plane.Map(plane => bind(new Table.Pass(plane))).IfNone(new TableTexture()),
            })),
            composed: static (state, composed) => Mapped(Mapped(state.Terms, composed.Second), composed.First),
            planar: static (state, planar) => state.Terms.Record(Terms.Of(new PlanarMapTerms { Map = state.Map, Homography = planar.Homography })),
            reprojection: static (state, reprojection) => state.Terms.Record(Terms.Of(bind => new ReprojectionMapTerms {
                Map = state.Map, Output = reprojection.Output.Terms, Input = reprojection.Input.Terms, Turn = reprojection.Turn,
                OutputWindow = Window(reprojection.Output, bind), InputWindow = Window(reprojection.Input, bind),
            })),
            displacement: static (state, displacement) => state.Terms.Record(
                Terms.Of(new DisplacementMapTerms { Map = state.Map, Center = displacement.Center, Field = displacement.Field.Code }).Record(Displaced(displacement.Field))),
            polar: static (state, polar) => state.Terms.Record(Terms.Of(new PolarMapTerms { Map = state.Map, Inverse = polar.Inverse.Flag, Center = polar.Center })),
            shaken: static (state, shaken) => state.Terms.Record(Terms.Of(new ShakenMapTerms {
                Map = state.Map,
                Shake = new PoseShakeTerms {
                    Rate = shaken.Shake.Rate, Amplitude = shaken.Shake.Amplitude, Rotation = shaken.Shake.Rotation, Zoom = shaken.Shake.Zoom, Octaves = shaken.Shake.Octaves.Terms,
                    Seed = shaken.Shake.Seed.Terms,
                },
                Time = shaken.Time, Motion = shaken.Motion, Placed = shaken.Placed,
            })));

    private static TableTexture Window(Projection lens, Func<Table, TableTexture> bind) =>
        lens is Projection.Fitted fitted
            ? bind(new Table.Pass(new PixelPass.Filtered(
                new PixelPass.Kernel(
                    new PixelKernel<FittedEdges>(new FittedEdges { Lens = fitted.Distorted.Terms }), [],
                    PixelExtent.Validated(int.Max(fitted.Extent.Width, fitted.Extent.Height) + 1, 4).ThrowIfFail()),
                new ImageFilter.RowMinimum())))
            : default;

    private static Terms Displaced(Displacement field) =>
        field.Switch(
            twirl: static twirl => Terms.Of(new TwirlTerms { Angle = twirl.Angle, Radius = twirl.Radius, Falloff = twirl.Falloff, Arms = twirl.Arms, ArmOffset = twirl.ArmOffset }),
            bulge: static bulge => Terms.Of(new BulgeTerms { Amount = bulge.Amount, Axes = bulge.Axes, Radius = bulge.Radius }),
            wave: static wave => Terms.Of(new WaveTerms {
                Profile = wave.Profile.Code, Count = wave.Count, Wavelength = new Vector2(wave.Wavelength.Low, wave.Wavelength.High),
                Amplitude = new Vector2(wave.Amplitude.Low, wave.Amplitude.High), Amount = wave.Amount, Direction = wave.Direction, Spread = wave.Spread, Shift = wave.Shift,
                HasRings = wave.Rings.IsSome.Flag, Turn = wave.Rings.Map(static ring => (float)ring.Turn.Radians).IfNone(0f),
                Radius = wave.Rings.Map(static ring => (float)ring.Radius).IfNone(0f), Seed = wave.Seed.Terms,
            }),
            turbulence: static turbulence => Terms.Of(new TurbulenceTerms { Source = turbulence.Source.Terms(turbulence.Time), Amount = turbulence.Amount, Seed = turbulence.Seed.Terms }),
            kaleidoscope: static kaleidoscope => Terms.Of(new KaleidoscopeTerms { Count = kaleidoscope.Count, Rotation = kaleidoscope.Rotation, Zoom = kaleidoscope.Zoom }));

    // --- [GENERATED]

    public static Option<Call> Generated(ProceduralField field) =>
        field.Switch(
            normals: static normals => Terms.Of(new NormalsTerms { Seed = normals.Seed.Terms, HasLines = normals.Lines.IsSome.Flag, Lines = normals.Lines.IfNone(0) }).Called(Named(normals)),
            tiled: static tiled => Terms.Of(bind => new TiledTerms {
                Tile = bind(new Table.Pass(tiled.Tile)), Frame = tiled.Frame, HasSeed = tiled.Seed.IsSome.Flag, Seed = tiled.Seed.Map(static seed => seed.Terms).IfNone(new SeedTerms()),
            }).Called(Named(tiled)),
            spectral: static _ => None,
            distance: static distance => Postfix(distance.Field, distance.Frame) switch {
                var steps => Fielded(steps, static program => Terms.Of(program)).Called(Named(distance)) with { Taps = steps.Count },
            },
            focus: static focus => Postfix(focus.Region, focus.Frame) switch {
                var steps => Fielded(steps, program => Terms.Of(new FocusTerms { Program = program, Feather = focus.Feather, Power = focus.Power, Cap = focus.Cap }))
                    .Called(Named(focus)) with { Taps = steps.Count },
            },
            spread: static spread => spread.Function.Switch<ProceduralField.Spread, Option<Call>>(spread,
                veiling: static (_, _) => None,
                diffraction: static (_, _) => None,
                bokeh: static (owner, bokeh) => Terms.Of(new SpreadBokehTerms { Iris = bokeh.Iris.Terms, Fringe = (float)bokeh.Fringe, Radii = bokeh.Radii }).Called(Named(owner, bokeh))),
            surface: static surface => surface.Glass.Switch(new SurfaceTerms { Scale = surface.Scale, Time = surface.Time, Seed = surface.Seed.Terms },
                raindrops: static (terms, drops) => Terms.Of(new SurfaceRaindropsTerms {
                    Surface = terms, Density = drops.Density, Size = drops.Size, Variation = drops.Variation, Softness = drops.Softness, Lens = drops.Lens, Trails = drops.Trails,
                    Direction = (float)drops.Direction.Radians, Fall = drops.Fall,
                }),
                blocks: static (terms, _) => Terms.Of(terms),
                canvas: static (terms, _) => Terms.Of(terms),
                frosted: static (terms, frosted) => Terms.Of(new SurfaceFrostedTerms { Surface = terms, Octaves = frosted.Octaves.Terms }),
                tinyLens: static (terms, _) => Terms.Of(terms)).Called(Named(surface, surface.Glass)),
            glyphs: static _ => None,
            noise: static noise => Terms.Of(new NoiseTerms { Source = noise.Source.Terms(noise.Time), Frame = noise.Frame, Seed = noise.Seed.Terms }).Called(Named(noise)),
            stMap: static stMap => Terms.Of(new STMapTerms { Width = (uint)stMap.Source.Width, Height = (uint)stMap.Source.Height }).Record(Mapped(Terms.Empty, stMap.Map))
                .Called(Named(stMap)));

    // --- [TABLES]

    private static readonly ConditionalWeakTable<ColorRamp, PixelPass> Ramps = new();
    private static readonly PixelExtent Texel = PixelExtent.Validated(1, 1).ThrowIfFail();
    private static readonly PixelExtent AcesColumns = PixelExtent.Validated(AcesHues + AcesWraps, AcesRows).ThrowIfFail();

    private const int AcesHues = 360;
    private const int AcesWraps = 3;
    private const int AcesRows = 3;

    public static PixelPass Lit(SignalLight light) =>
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
        new Table.Texels([.. values.Span.ToArray().Cast<float>().Select(static value => new Vector4(value, 0f, 0f, 0f))], values.Width);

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

    // --- [TERMS]

    private static MonotonicSpanTerms Spanned(Option<CurveInversion> inversion, int channel) =>
        inversion.Map(held => held.Channels[channel]).Map(static span => new MonotonicSpanTerms { Rising = span.Rising.Flag, Start = span.Start, End = span.End }).IfNone(new MonotonicSpanTerms());

    private static Vector4 Wheel(GradingRgbm wheel) => new(wheel.Red, wheel.Green, wheel.Blue, wheel.Master);

    private static PullTerms Pulled(PositionalOperation.Pull pull, Func<Table, TableTexture> bind) => new() { Color = bind(new Table.Pass(Lit(pull.Color))), Alpha = pull.Color.Linear.W };

    private static DitherTerms Thresholded(ThresholdMap thresholds, Func<Table, TableTexture> bind) =>
        new() {
            Thresholds = thresholds.Switch(bind,
                rounding: static (_, _) => new TableTexture(),
                ordered: static (bound, ordered) => bound(Texels(ordered.Thresholds)),
                whiteNoise: static (_, _) => new TableTexture(),
                blueNoise: static (bound, _) => bound(new Table.Pass(ThresholdMap.BlueNoise.Texture))),
        };

    private static DitherTerms Diffused(DiffusionKernel diffusion, Func<Table, TableTexture> bind) => new() { Weights = bind(Texels(diffusion.Weights)), Offset = diffusion.Offset };

    private static TableTexture Read(ColorTransform.Photoreceptor receptor, FrameStatistic statistic, PixelPass input, Func<Table, TableTexture> bind) =>
        receptor.Statistics.Find(read => ReferenceEquals(read, statistic)).Map(read => bind(Statistic(input, read, receptor.Working))).IfNone(new TableTexture());

    private static Terms Shaped(ColorTransform.ToneCurve curve, PixelPass input) =>
        curve.Shape.Switch((ToneCurve: new ToneCurveTerms { PreserveHue = curve.PreserveHue }, Input: input),
            sigmoid: static (state, sigmoid) => Terms.Of(new ToneCurveSigmoidTerms {
                ToneCurve = state.ToneCurve, White = sigmoid.White, Offset = sigmoid.Offset, Exponent = sigmoid.Exponent, Skew = sigmoid.Skew, MiddleGray = Metering.MiddleGray,
            }),
            segmented: static (state, segmented) => Terms.Of(new ToneCurveSegmentedTerms {
                ToneCurve = state.ToneCurve, Toe = segmented.Toe, Shoulder = segmented.Shoulder, End = segmented.End, Top = segmented.Top, Gamma = segmented.Gamma, White = segmented.White,
            }),
            drago: static (state, drago) => Terms.Of(bind => new ToneCurveDragoTerms {
                ToneCurve = state.ToneCurve, Bias = drago.Bias, White = Leveled(drago.White, state.Input, bind), Scale = drago.Scale,
            }),
            reinhard: static (state, _) => Terms.Of(state.ToneCurve),
            reinhardExtended: static (state, extended) => Terms.Of(bind => new ToneCurveReinhardExtendedTerms { ToneCurve = state.ToneCurve, White = Leveled(extended.White, state.Input, bind) }),
            hable: static (state, hable) => Terms.Of(bind => new ToneCurveHableTerms {
                ToneCurve = state.ToneCurve, A = hable.A, B = hable.B, C = hable.C, D = hable.D, E = hable.E, F = hable.F, White = Leveled(hable.White, state.Input, bind),
            }));

    private static WhiteLevelTerms Leveled(WhiteLevel level, PixelPass input, Func<Table, TableTexture> bind) =>
        level.Switch((Input: input, Bind: bind),
            @fixed: static (_, held) => new WhiteLevelTerms { Value = held.Value },
            measured: static (state, measured) => new WhiteLevelTerms { Statistic = state.Bind(Statistic(state.Input, measured.Statistic, measured.Working)) });

    private static Table.Pass Statistic(PixelPass input, FrameStatistic statistic, Gamut working) => new Table.Pass(new PixelPass.Measured(input, new Measurement.Luminance(statistic, working)));

    // --- [FIELDS]

    private static Terms Fielded(Seq<(FieldInstructionTerms Instruction, int Change)> program, Func<FieldProgramTerms, Terms> record) =>
        Need(program) switch {
            var depth => program.Fold(
                record(new FieldProgramTerms {
                    Count = (uint)program.Count,
                    Depth = (uint)Fault.Unless(depth <= (int)FieldLimit.Stack, MetalReason.Overflow, (depth, FieldLimit.Stack)).Map(_ => depth).ThrowIfFail(),
                }),
                static (terms, step) => terms.Record(Terms.Of(step.Instruction))),
        };

    private static int Need(Seq<(FieldInstructionTerms Instruction, int Change)> program) => program.Scan(0, static (depth, step) => depth + step.Change).Max(0);

    private static Seq<(FieldInstructionTerms Instruction, int Change)> Joined(
        Seq<(FieldInstructionTerms Instruction, int Change)> first, Seq<(FieldInstructionTerms Instruction, int Change)> second, bool commutes) =>
        commutes && Need(second) > Need(first) ? second + first : first + second;

    private static Seq<(FieldInstructionTerms Instruction, int Change)> Postfix(DistanceField field, Matrix3x2 frame) =>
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

    private static (FieldInstructionTerms Instruction, int Change) Leaf(DistanceField node, Matrix3x2 frame, Vector4 first, Vector4 second) =>
        (new FieldInstructionTerms { Code = node.Code, Frame = frame, First = first, Second = second }, 1);

    private static (FieldInstructionTerms Instruction, int Change) Operator(DistanceField node, float value, int change) =>
        (new FieldInstructionTerms { Code = node.Code, Frame = Matrix3x2.Identity, First = new Vector4(value, 0f, 0f, 0f) }, change);

    // --- [CODES]

    internal static string Named(object value) => JsonNamingPolicy.SnakeCaseLower.ConvertName(value.GetType().Name);

    internal static string Named(object value, object variant) => $"{Named(value)}_{Named(variant)}";
}
