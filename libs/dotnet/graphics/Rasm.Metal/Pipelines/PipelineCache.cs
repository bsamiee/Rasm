using System.Buffers.Binary;
using System.Collections.Generic;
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
using Wacton.Unicolour;

namespace Rasm.Metal.Pipelines;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial record TextureBinding {
    public sealed record Pass(PixelPass Source) : TextureBinding;
    public sealed record Texels(ImmutableArray<Vector4> Values, int Width) : TextureBinding;
    public sealed record Lattice(Lut3D Values) : TextureBinding;
    public sealed record Curve(Lut1D Values) : TextureBinding;
}

internal sealed record Binding(int Offset, TextureBinding Source);

internal sealed record Parameters(ImmutableArray<byte> Bytes, Seq<Binding> Bindings) {
    internal static readonly int s_span = Unsafe.SizeOf<rasm_metal_step_header>();

    internal static Parameters NoArguments { get; } = new([], []);

    internal static Parameters Of<T>(T value) where T : unmanaged => new([.. MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value))], []);

    internal static Parameters Of<T>(Func<Func<TextureBinding, rasm_metal_table_texture>, T> written) where T : unmanaged {
        List<TextureBinding> tables = [with(Slots<T>.s_offsets.Count)];
        T value = written(table => {
            tables.Add(table);
            return new rasm_metal_table_texture { handle = (ulong)tables.Count };
        });
        ImmutableArray<byte> bytes = [.. MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value))];
        return new Parameters(bytes, Slots<T>.s_offsets
            .Map(offset => (Offset: offset, Handle: BinaryPrimitives.ReadUInt64LittleEndian(bytes.AsSpan(offset..))))
            .Filter(static slot => slot.Handle is not 0)
            .Map(slot => new Binding(slot.Offset, tables[(int)slot.Handle - 1])));
    }

    internal Parameters Record(Parameters content) => Record(Seq(content));

    internal Parameters Record(Seq<Parameters> contents) {
        Seq<Parameters> bodies = contents.Map(static content => content.Aligned(s_span)).Strict();
        Parameters head = Aligned(s_span);
        Seq<int> starts = bodies.Scan(head.Bytes.Length, static (at, body) => at + s_span + body.Bytes.Length).Strict();
        Seq<(Parameters Body, int At)> placed = bodies.Map((body, index) => (body, starts[index])).Strict();
        byte[] bytes = new byte[starts[bodies.Count]];
        head.Bytes.CopyTo(bytes);
        placed.Iter(step => {
            rasm_metal_step_header header = new() { stride = (uint)(s_span + step.Body.Bytes.Length) };
            MemoryMarshal.AsBytes(new ReadOnlySpan<rasm_metal_step_header>(in header)).CopyTo(bytes.AsSpan(step.At));
            step.Body.Bytes.CopyTo(bytes, step.At + s_span);
        });
        return new Parameters(
            ImmutableCollectionsMarshal.AsImmutableArray(bytes),
            head.Bindings + placed.Bind(static step => step.Body.Bindings.Map(binding => binding with { Offset = binding.Offset + step.At + s_span })).Strict());
    }

    internal KernelDispatch Called(string function) => new(typeof(KernelDispatch).Assembly, function, Aligned(s_span));

    private Parameters Aligned(int alignment)
        => (Bytes.Length % alignment) switch { 0 => this, var over => this with { Bytes = Bytes.AddRange(new byte[alignment - over]) } };

    private static class Slots<T> where T : unmanaged {
        internal static readonly Seq<int> s_offsets = Within(typeof(T)).Map(static slot => slot.Shift + (slot.Path.IsEmpty ? 0 : Offset([.. slot.Path]))).Strict();

        private static int Offset(FieldInfo[] path) {
            object boxed = default(T);
            TypedReference slot = TypedReference.MakeTypedReference(boxed, path);
            return (int)Unsafe.ByteOffset(ref Unsafe.As<T, byte>(ref Unsafe.Unbox<T>(boxed)), ref Unsafe.As<rasm_metal_table_texture, byte>(ref __refvalue(slot, rasm_metal_table_texture)));
        }
    }

    private static Seq<(Seq<FieldInfo> Path, int Shift)> Within(Type type)
        => type switch {
            _ when type == typeof(rasm_metal_table_texture) => [([], 0)], { IsPrimitive: true } or { IsEnum: true } => [],
            _ when type.GetCustomAttribute<InlineArrayAttribute>() is { Length: var length } && type.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic) is [var element] =>
                toSeq(Range(0, length)).Bind(index => Within(element.FieldType).Map(slot => (element.Cons(slot.Path), slot.Shift + (index * RuntimeHelpers.SizeOf(element.FieldType.TypeHandle))))),
            _ => toSeq(type.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic)).Bind(static field => Within(field.FieldType).Map(slot => (field.Cons(slot.Path), slot.Shift))),
        };
}

internal sealed record KernelDispatch(Assembly Library, string Function, Parameters Parameters) {
    internal long WorkUnits { get; init; } = 1L;
    internal Option<int> Wavefront { get; init; }
    internal bool Vertical { get; init; }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PipelineCache(IMTLDevice device) : IDisposable {
    private const string ProgramKernel = "color_program";
    private const string RunFunction = "color_run";
    private const string StepFunction = "next_step";
    private const int PipelineCapacity = 256;
    private const int LibraryCapacity = 32;

    private static readonly Lock s_stitchGraphGate = new();

    private readonly IScopedCache<Assembly, IMTLLibrary> _libraries =
        new ConcurrentLruBuilder<Assembly, IMTLLibrary>().WithCapacity(LibraryCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly IScopedCache<Seq<string>, IMTLComputePipelineState> _runs =
        new ConcurrentLruBuilder<Seq<string>, IMTLComputePipelineState>().WithCapacity(PipelineCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly IScopedCache<(Assembly Library, string Entry), IMTLComputePipelineState> _kernels =
        new ConcurrentLruBuilder<(Assembly Library, string Entry), IMTLComputePipelineState>().WithCapacity(PipelineCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();

    // --- [PIPELINES]

    internal IO<Lifetime<IMTLComputePipelineState>> Run(Seq<string> functions)
        => use(IO.lift(() => Cached(_runs, functions, named => Library(typeof(PipelineCache).Assembly).Bind(library => StitchedFrom(library, named)))));

    internal IO<Lifetime<IMTLComputePipelineState>> Kernel(Assembly library, string entry)
        => use(IO.lift(() => Cached(_kernels, (library, entry), KernelPipeline)));

    private Fin<IMTLComputePipelineState> KernelPipeline((Assembly Library, string Entry) key)
        => Function(key.Library, key.Entry).Bind(function => {
            using IMTLFunction owned = function;
            return Refused(device.CreateComputePipelineState(owned, out NSError error), error, key.Entry);
        });

    internal static Fin<Lifetime<T>> Cached<TKey, T>(IScopedCache<TKey, T> cache, TKey key, Func<TKey, Fin<T>> create) where TKey : notnull where T : IDisposable
        => cache.ScopedTryGet(key, out Lifetime<T>? held)
            ? held
            : Try.lift(() => cache.ScopedGetOrAdd(key, static (missing, factory) => new Scoped<T>(factory(missing).ThrowIfFail()), create)).Run();

    private Fin<IMTLComputePipelineState> StitchedFrom(Lifetime<IMTLLibrary> library, Seq<string> functions) {
        using Lifetime<IMTLLibrary> ownedLibrary = library;
        return functions.Distinct().Add(StepFunction)
            .TraverseM(name => use(IO.lift(() => Function(ownedLibrary.Value, name)))).As()
            .Bind(linked => IO.lift(() => {
                using MTLFunctionStitchingGraph graph = Graph(functions, out Seq<MTLFunctionStitchingFunctionNode> graphNodes);
                try {
                    using MTLStitchedLibraryDescriptor stitchedDescriptor = new() { FunctionGraphs = [graph], Functions = [.. linked] };
                    return Refused(device.CreateLibrary(stitchedDescriptor, out NSError? error), error, functions).Bind(stitched => {
                        using IMTLLibrary ownedStitched = stitched;
                        return CompileStitched(ownedLibrary.Value, ownedStitched, functions);
                    });
                } finally {
                    graphNodes.Iter(static node => node.Dispose());
                }
            })).Bracket().RunSafe();
    }

    private Fin<IMTLComputePipelineState> CompileStitched(IMTLLibrary library, IMTLLibrary stitched, Seq<string> functions)
        => Function(stitched, RunFunction).Bind(run => {
            using IMTLFunction ownedRun = run;
            return Function(library, ProgramKernel).Bind(program => {
                using IMTLFunction ownedProgram = program;
                using MTLLinkedFunctions linkedFunctions = Linked(ownedRun);
                using MTLComputePipelineDescriptor descriptor = new() { ComputeFunction = ownedProgram, LinkedFunctions = linkedFunctions };
                return Refused(
                    device.CreateComputePipelineState(descriptor, MTLPipelineOption.None, out MTLComputePipelineReflection _, out NSError pipelineError),
                    pipelineError, functions);
            });
        });

    private static MTLLinkedFunctions Linked(IMTLFunction run) {
        MTLLinkedFunctions linked = MTLLinkedFunctions.Create();
        linked.PrivateFunctions = [run];
        return linked;
    }

    private static MTLFunctionStitchingGraph Graph(Seq<string> functions, out Seq<MTLFunctionStitchingFunctionNode> nodes) {
        lock (s_stitchGraphGate) {
            using MTLFunctionStitchingInputNode color = new(0);
            using MTLFunctionStitchingInputNode position = new(1);
            using MTLFunctionStitchingInputNode extent = new(2);
            using MTLFunctionStitchingInputNode first = new(3);
            nodes = functions.Fold(
                (Nodes: Seq<MTLFunctionStitchingFunctionNode>(), Color: (IMTLFunctionStitchingNode)color, Step: (IMTLFunctionStitchingNode)first),
                (state, name) => (state.Nodes.IsEmpty ? state.Step : new MTLFunctionStitchingFunctionNode(StepFunction, [state.Step], [])) switch {
                    var step => new MTLFunctionStitchingFunctionNode(name, [state.Color, position, extent, step], []) switch {
                        var applied => (step is MTLFunctionStitchingFunctionNode advanced ? state.Nodes.Add(advanced).Add(applied) : state.Nodes.Add(applied), applied, step),
                    },
                }).Nodes;
            return new MTLFunctionStitchingGraph(RunFunction, [.. nodes], nodes.LastOrDefault(), []);
        }
    }

    // --- [LIBRARIES]

    private Fin<Lifetime<IMTLLibrary>> Library(Assembly assembly)
        => Cached(_libraries, assembly, source =>
            from name in Optional(source.GetName().Name).ToFin(Fault.Of(MetalReason.Missing, source))
            from stream in Optional(source.GetManifestResourceStream($"{name}.metallib") as UnmanagedMemoryStream).ToFin(Fault.Of(MetalReason.Missing, name))
            from library in Loaded(stream, name)
            select library);

    private unsafe Fin<IMTLLibrary> Loaded(UnmanagedMemoryStream stream, string name) {
        using UnmanagedMemoryStream owned = stream;
        using DispatchData data = DispatchData.FromReadOnlySpan(new ReadOnlySpan<byte>(owned.PositionPointer, checked((int)owned.Length)));
        return Refused(device.CreateLibrary(data, out NSError error), error, name);
    }

    internal Fin<IMTLFunction> Function(Assembly library, string name)
        => Library(library).Bind(loaded => {
            using Lifetime<IMTLLibrary> held = loaded;
            return Function(held.Value, name);
        });

    private static Fin<IMTLFunction> Function(IMTLLibrary library, string name)
        => Optional(library.CreateFunction(name)).ToFin(Fault.Of(MetalReason.Missing, name));

    internal static Fin<T> Refused<T>(T? made, NSError? error, object subject) where T : class
        => Optional(made).ToFin(Fault.Of(MetalReason.Refused, subject, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));

    // --- [RELEASE]

    public void Dispose() {
        _runs.Clear();
        _kernels.Clear();
        _libraries.Clear();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ShaderCalls {
    private static readonly Func<Type, string> s_names = memoUnsafe<Type, string>(static type => JsonNamingPolicy.SnakeCaseLower.ConvertName(type.Name));
    private static readonly Func<(Type Owner, Type Variant), string> s_variants = memoUnsafe<(Type Owner, Type Variant), string>(static pair => $"{s_names(pair.Owner)}_{s_names(pair.Variant)}");

    // --- [ALPHA]

    internal static KernelDispatch Unpremultiply { get; } = Parameters.NoArguments.Called(Named(new PositionalOperation.Unpremultiply()));

    internal static KernelDispatch Premultiply { get; } = Parameters.NoArguments.Called(Named(new PositionalOperation.Premultiply()));

    // --- [COLOR]

    internal static Seq<KernelDispatch> Color(ColorTransform transform, PixelPass input)
        => transform.Switch(input,
            cube: static (_, cube) => [Parameters.Of(bind => new Cube_parameters {
                interpolation = cube.Interpolation.Code(), size = (uint)cube.Lattice.Size, domain_minimum = cube.Lattice.DomainMinimum, domain_maximum = cube.Lattice.DomainMaximum,
                lattice = bind(new TextureBinding.Lattice(cube.Lattice)),
            }).Called(Named(cube))],
            channelCurve: static (_, curve) => [Parameters.Of(bind => new Channel_curve_parameters {
                table = bind(new TextureBinding.Curve(curve.Table)), domain_minimum = curve.Table.DomainMinimum, domain_maximum = curve.Table.DomainMaximum,
                red = Spanned(curve.Inversion, 0), green = Spanned(curve.Inversion, 1), blue = Spanned(curve.Inversion, 2), length = (uint)curve.Table.Length,
                flags = (curve.Table.HalfDomain ? Channel_curve_flags.channel_curve_flag_half_domain : Channel_curve_flags.channel_curve_flag_none)
                    | (curve.Inversion.IsSome ? Channel_curve_flags.channel_curve_flag_inverted : Channel_curve_flags.channel_curve_flag_none),
                hue_adjust = curve.HueAdjust.Flag,
            }).Called(Named(curve))],
            affine: static (_, affine) => [Parameters.Of(ParameterMaps.Map(affine)).Called(Named(affine))],
            range: static (_, range) => [Parameters.Of(Ranged(range)).Called(Named(range))],
            log: static (_, log) => [Parameters.Of(new Log_parameters { curve = log.Curve.Parameters, inverted = log.Inverted.Flag }).Called(Named(log))],
            exponent: static (_, exponent) => [Parameters.Of(new Exponent_parameters {
                mon_curve = exponent.Style.MonCurve.Flag, mirror = exponent.Style.Mirror.Flag, pass_thru = exponent.Style.PassThru.Flag, forward = exponent.Style.Forward.Flag,
                power = exponent.Power, offset = exponent.Offset,
            }).Called(Named(exponent))],
            cdl: static (_, cdl) => [Parameters.Of(new Cdl_parameters {
                forward = cdl.Style.Forward.Flag, clamps = cdl.Style.Clamps.Flag, slope = Directed(cdl.Style, cdl.Slope), offset = cdl.Offset, power = Directed(cdl.Style, cdl.Power),
                saturation = Directed(cdl.Style, new Vector3(cdl.Saturation)).X, luma = CdlStyle.Luma,
            }).Called(Named(cdl))],
            transfer: static (_, transfer) => transfer.Function is Transfer.Linear ? [] : [Transferred(transfer.Function, transfer.Inverted).Called(Named(transfer, transfer.Function))],
            gamutCompression: static (_, compression) => [Parameters.Of(new Gamut_compression_parameters {
                threshold = compression.Compression.Threshold, scale = compression.Compression.Scale, power = compression.Compression.Power, inverted = compression.Inverted.Flag,
            }).Called(Named(compression))],
            primary: static (_, primary) => [Parameters.Of(ParameterMaps.Map(primary.Correction) with { luminance = primary.Working.Luminance }).Called(Named(primary))],
            tone: static (_, tone) => [Parameters.Of(bind => new Tone_parameters { zones = bind(Zones(tone.Zones)), style = tone.Style.Parameters, zone_count = (uint)tone.Zones.Count }).Called(Named(tone))],
            rgbCurve: static (_, curve) => [Parameters.Of(bind => new Rgb_curve_parameters {
                style = curve.Style.Parameters, preserve_hue = curve.PreserveHue, curves = bind(Knotted([Some(curve.Red), Some(curve.Green), Some(curve.Blue), Some(curve.Master)])),
            }).Called(Named(curve))],
            hueCurve: static (_, curve) => [Parameters.Of(bind => new Hue_curve_parameters {
                style = curve.Style.Parameters, luminance = curve.Working.Luminance, curves = bind(Knotted(s_hues.Map(kind => curve.Curves.Find(kind)))),
            }).Called(Named(curve))],
            hueRange: static (_, range) => [Parameters.Of(new Hue_range_parameters {
                center = range.Qualifier.Center, width = range.Qualifier.Width, softness = range.Qualifier.Softness, style = range.Style.Parameters, luminance = range.Working.Luminance,
                shift = range.Shift, saturation = range.Saturation, gain = range.Gain, isolated = range.Isolated.Flag,
            }).Called(Named(range))],
            wheels: static (_, wheels) => [Parameters.Of(new Wheels_parameters {
                global = Wheel(wheels.Controls.Global), shadows = Wheel(wheels.Controls.Shadows), midtones = Wheel(wheels.Controls.Midtones), highlights = Wheel(wheels.Controls.Highlights),
                shadows_end = wheels.Controls.ShadowsEnd, highlights_start = wheels.Controls.HighlightsStart, highlights_end = wheels.Controls.HighlightsStart + wheels.Controls.HighlightsWidth,
                luminance = wheels.Working.Luminance,
            }).Called(Named(wheels))],
            ramp: static (_, ramp) => [Parameters.Of(bind => new Ramp_parameters {
                luminance = ramp.Working.Luminance, offset = ramp.Colors.Sampling.Offset, colors = bind(new TextureBinding.Pass(new PixelPass.Point(Ramped(ramp.Colors).Colors, ramp.TableEncoding))),
                opacity = bind(Ramped(ramp.Colors).Opacity),
            }).Called(Named(ramp))],
            toneCurve: static (input, curve) => [Shaped(curve, input).Called(Named(curve, curve.Shape))],
            aces: static (_, aces) => [Parameters.Of(bind => {
                (Aces_rendering rendering, TextureBinding.Pass tables) = Rendered(aces.Rendering);
                return new Aces_parameters { tables = bind(tables), rendering = rendering, inverted = aces.Inverted.Flag };
            }).Called(Named(aces))],
            eetf: static (_, eetf) => [Parameters.Of(new Eetf_parameters {
                source = (float)eetf.Source.Nits.ToDouble(), peak = (float)eetf.Peak.Nits.ToDouble(), black = eetf.Black, knee_offset = eetf.KneeOffset, signal = eetf.Signal.Range.Parameters,
            }).Called(Named(eetf))],
            negativeDesaturation: static (_, desaturation) => [Parameters.NoArguments.Called(Named(desaturation))],
            pbrNeutral: static (_, neutral) => [Parameters.NoArguments.Called(Named(neutral))],
            photoreceptor: static (input, receptor) => [Parameters.Of(bind => new Photoreceptor_parameters {
                intensity = receptor.Intensity, has_contrast = receptor.Contrast.IsSome.Flag, contrast = receptor.Contrast.IfNone(0f), light = receptor.Light, chromatic = receptor.Chromatic,
                luminance = receptor.Working.Luminance, log_mean = Read(receptor, FrameStatistic.LogMean, input, bind), log_maximum = Read(receptor, FrameStatistic.LogMaximum, input, bind),
                log_minimum = Read(receptor, FrameStatistic.LogMinimum, input, bind), mean_color = Read(receptor, FrameStatistic.MeanColor, input, bind),
            }).Called(Named(receptor))],
            film: static (_, film) => [Parameters.Of(ParameterMaps.Map(film.Stock) with {
                has_black_point = film.Stock.BlackPoint.IsSome.Flag, black_point = film.Stock.BlackPoint.IfNone(0f), extension = film.Extension, back = film.Back,
            }).Called(Named(film))],
            sequence: static (input, sequence) => sequence.Steps.Bind(step => Color(step, input)));

    internal static Parameters Transferred(Transfer function, bool inverted)
        => function.Switch(new Transfer_parameters { inverted = inverted.Flag },
            linear: static (transfer, _) => Parameters.Of(transfer),
            gamma: static (transfer, gamma) => Parameters.Of(new Transfer_gamma_parameters { transfer = transfer, exponent = gamma.Exponent, offset = gamma.Offset }),
            pq: static (transfer, pq) => Parameters.Of(new Transfer_pq_parameters { transfer = transfer, range = pq.Range.Parameters }),
            hlg: static (transfer, hlg) => Parameters.Of(new Transfer_hlg_parameters { transfer = transfer, range = hlg.Range.Parameters, luminance = Gamut.Rec2020.Luminance }),
            acesCc: static (transfer, _) => Parameters.Of(transfer),
            log: static (transfer, log) => Parameters.Of(log.Lower.Match(
                Some: segment => segment.Switch(new Transfer_log_parameters { transfer = transfer, curve = log.Curve.Parameters, has_lower = true.Flag, lower = segment.Code },
                    logarithmic: static (parameters, logarithmic) => parameters with { joint = logarithmic.Joint, below = logarithmic.Curve.Parameters },
                    power: static (parameters, power) => parameters with { joint = power.Joint, scale = power.Scale, shift = power.Shift, exponent = power.Exponent }),
                None: () => new Transfer_log_parameters { transfer = transfer, curve = log.Curve.Parameters })));

    // --- [POSITIONAL]

    internal static Fin<KernelDispatch> Positional(PositionalOperation operation)
        => operation.Switch(
            pull: static pull => pull.Field.Switch(pull,
                illumination: static (owner, illumination) => Parameters.Of(bind => new Pull_illumination_parameters {
                    color = bind(new TextureBinding.Pass(Lit(owner.Color))), lens = illumination.Lens.Parameters, alpha = owner.Color.Linear.W,
                }),
                coverage: static (owner, coverage) => Fielded(Postfix(coverage.Field, Matrix3x2.Identity),
                    program => Parameters.Of(bind => new Pull_coverage_parameters {
                        color = bind(new TextureBinding.Pass(Lit(owner.Color))), program = program, alpha = owner.Color.Linear.W, band = coverage.Band,
                    }))).Map(parameters => parameters.Called(Named(pull, pull.Field))),
            matte: static matte => Parameters.Of(bind => new Matte_parameters { table = bind(new TextureBinding.Pass(matte.Table)) }).Called(Named(matte)),
            worldPosition: static world => Parameters.Of(new World_position_parameters { camera = world.Camera.Parameters, axes = world.Axes }).Called(Named(world)),
            photonNoise: static noise => Parameters.Of(new Photon_noise_parameters {
                shot = noise.Shot, read = noise.Read, mix = noise.Mix, luminance = noise.Working.Luminance, seed = noise.Seed.Parameters,
            }).Called(Named(noise)),
            grain: static grain => Parameters.Of(bind => float.Exp2(grain.Bands.Exposure) switch {
                var gain => new Grain_parameters {
                    draws = bind(new TextureBinding.Pass(grain.Draws)), mix = grain.Mix, bias = grain.Bias, luminance = grain.Working.Luminance, shadows = grain.Bands.Shadows, midtones = grain.Bands.Midtones,
                    highlights = grain.Bands.Highlights, slopes = new Vector2(gain) / new Vector2(grain.Bands.Edge, grain.Bands.Width), onset = (grain.Bands.Edge + grain.Bands.Span) / gain,
                },
            }).Called(Named(grain)),
            sharpen: static sharpen => Parameters.Of(bind => new Sharpen_parameters {
                laplacian = bind(new TextureBinding.Pass(sharpen.Laplacian)), rise = bind(new TextureBinding.Pass(sharpen.Rise)), amount = sharpen.Amount, scale = sharpen.Scale,
            }).Called(Named(sharpen)),
            brightPass: static bright => Parameters.Of(ParameterMaps.Map(bright)).Called(Named(bright)),
            raster: static raster => Parameters.Of(new Raster_parameters {
                lines = raster.Lines, interlaced = raster.Interlaced.Flag, count = raster.Count, beam = raster.Beam,
                mask = ParameterMaps.Map(raster.Mask), pitch = (float)raster.Pitch, strength = raster.Strength, depth = (float)raster.Depth,
            }).Called(Named(raster)),
            snow: static snow => Parameters.Of(ParameterMaps.Map(snow)).Called(Named(snow)),
            crossColor: static cross => Parameters.Of(bind => new Cross_color_parameters {
                lowpass = bind(new TextureBinding.Pass(cross.Lowpass)), subcarrier = (float)cross.Standard.Subcarrier,
                phase = (float)double.Ieee754Remainder(cross.Standard.Cycles * (cross.Count * cross.Standard.Lines), 1d), advance = (float)double.Ieee754Remainder(cross.Standard.Cycles, 1d),
                lines = cross.Lines, alternates = cross.Standard.Alternates.Flag, odd = long.IsOddInteger(cross.Count * cross.Standard.Lines).Flag, amount = cross.Amount,
            }).Called(Named(cross)),
            channels: static channels => Parameters.Of(bind => new Channels_parameters {
                source = bind(new TextureBinding.Pass(channels.Source)), red = channels.Red.Code, green = channels.Green.Code, blue = channels.Blue.Code, alpha = channels.Alpha.Code,
            }).Called(Named(channels)),
            opaque: static opaque => Parameters.NoArguments.Called(Named(opaque)),
            unpremultiply: static _ => Unpremultiply,
            premultiply: static _ => Premultiply,
            edgeSource: static edge => edge.Source.Switch(
                color: static _ => Parameters.NoArguments,
                hue: static _ => Parameters.NoArguments,
                saturation: static _ => Parameters.NoArguments,
                value: static _ => Parameters.NoArguments,
                alpha: static _ => Parameters.NoArguments,
                luma: static luma => Parameters.Of(new Edge_source_luma_parameters { luminance = luma.Working.Luminance })).Called(Named(edge, edge.Source)),
            bokehDepth: static depth => {
                double focalLength = depth.Focus.FocalLength.Meters.ToDouble();
                double focusDistance = depth.Focus.FocusDistance.Meters.ToDouble();
                float roundedFocusDistance = (float)focusDistance;
                Vector2 windowSize = depth.Lens.Window.Size;
                double pixelsPerDiameter = depth.Lens.Extent.ShortSide / (2d * float.Min(windowSize.X, windowSize.Y));
                double radiusScale = focalLength / (focusDistance - focalLength) * pixelsPerDiameter / depth.Focus.FNumber;
                return Parameters.Of(new Bokeh_depth_parameters {
                    focus_distance = roundedFocusDistance,
                    focus_distance_residual = (float)(focusDistance - roundedFocusDistance),
                    radius_scale = (float)radiusScale,
                    cap = (float)depth.Cap,
                }).Called(Named(depth));
            },
            reciprocal: static reciprocal => Parameters.NoArguments.Called(Named(reciprocal)));

    // --- [KERNELS]

    internal static KernelDispatch Kernel(PixelKernel kernel) => new(kernel.Library, kernel.Entry, new Parameters([.. kernel.Parameters.Span], [])) { WorkUnits = kernel.Taps };

    internal static Work.Kernel Kernel(PixelKernel kernel, Seq<PixelPass> arguments) => new(Kernel(kernel), arguments, kernel.Tables);

    // --- [QUANTIZATION]

    internal static KernelDispatch Uniform(QuantizationScheme.Uniform uniform)
        => uniform.Method.Pattern.Match(
            Left: thresholds => Parameters.Of(bind => new Uniform_parameters { max_code = uniform.Levels.MaxCode, amount = uniform.Amount, dither = Thresholded(thresholds, bind) })
                .Called(Named(uniform, thresholds)),
            Right: diffusion => Parameters.Of(bind => new Uniform_parameters { max_code = uniform.Levels.MaxCode, amount = uniform.Amount, dither = Diffused(diffusion, bind) })
                .Called(Named(uniform, diffusion)) with { WorkUnits = diffusion.Weights.Length, Wavefront = diffusion.Weights.Width });

    internal static KernelDispatch Posterized(QuantizationScheme.Posterized posterized)
        => Parameters.Of(bind => new Posterized_parameters {
            max_code = posterized.Levels.MaxCode, amount = posterized.Amount, preserve_hue = posterized.PreserveHue, cell = posterized.Cell,
            thresholds = Thresholded(ThresholdMap.Bayer8, bind).thresholds,
        }).Called(Named(posterized));

    internal static Option<KernelDispatch> Palette(QuantizationScheme.Palette palette)
        => palette.Strength is 0f
            ? None
            : palette.Method.Pattern.Match(
                Left: thresholds => Some(thresholds).Filter(static map => map is not ThresholdMap.Rounding)
                    .Map(map => Parameters.Of(bind => new Palette_parameters { strength = palette.Strength, dither = Thresholded(map, bind) }).Called(Named(palette, map))),
                Right: diffusion => Some(Parameters.Of(bind => new Palette_parameters { strength = palette.Strength, dither = Diffused(diffusion, bind) }).Called(Named(palette, diffusion)) with {
                    WorkUnits = diffusion.Weights.Length,
                    Wavefront = diffusion.Weights.Width,
                }));

    // --- [COMPOSITING]

    internal static KernelDispatch Composited(PixelPass.Composited composited)
        => composited.Masks.Fold(
                Parameters.Of(new Composited_parameters {
                    mode = composited.Mode.Code, opacity = composited.Opacity, alpha = composited.Alpha.Code(),
                    masks = (uint)composited.Masks.Count,
                }),
                static (parameters, mask) => parameters.Record(Parameters.Of(bind => mask.Key.Switch(
                    new Mask_parameters {
                        operation = mask.Operation.Code, inverted = mask.Inverted.Flag, key = mask.Key.Code,
                        matte = mask.Matte.Map(matte => bind(new TextureBinding.Pass(matte))).IfNone(new rasm_metal_table_texture()),
                    },
                    alpha: static (keyed, _) => keyed,
                    lightness: static (keyed, lightness) => keyed with { luminance = lightness.Working.Luminance },
                    luminance: static (keyed, luminance) => keyed with { luminance = luminance.Working.Luminance, levels = new Vector2(luminance.Levels.Low, luminance.Levels.High) },
                    clipping: static (keyed, clipping) => keyed with { levels = new Vector2(clipping.Levels.Low, clipping.Levels.High) }))))
            .Called(Named(composited)) with { WorkUnits = 1L + composited.Masks.Count };

    // --- [WARPING]

    internal static Fin<KernelDispatch> Warped(PixelPass.Warped warped)
        => warped.Samples.FoldM(
                Parameters.Of(new Warped_parameters { samples = (uint)warped.Samples.Count }),
                static (parameters, sample) => Mapped(Parameters.Of(new Warp_sample_parameters { gains = sample.Gains }), sample.Map).Map(parameters.Record)).As()
            .Map(parameters => parameters.Called(Named(warped)) with { WorkUnits = warped.Samples.Sum(static sample => WorkUnitsOf(sample.Map) + Window(sample.Map.Sampling)) });

    private static long WorkUnitsOf(CoordinateMap map)
        => map.Switch(
            stMap: static _ => 4L,
            offsets: static offsets => Window(offsets.Sampling),
            gradient: static gradient => (gradient.Plane.IsSome ? 9L : 8L) * Window(gradient.Sampling),
            composed: static composed => WorkUnitsOf(composed.First) + WorkUnitsOf(composed.Second),
            planar: static _ => 1L,
            reprojection: static _ => 1L,
            displacement: static displacement => displacement.Field is Displacement.Wave wave ? long.Max(wave.Count, 1) : 1L,
            polar: static _ => 1L,
            shaken: static _ => 1L);

    private static long Window(Sampling sampling) => long.Max(1L, 4L * sampling.Reach * sampling.Reach);

    private static Fin<Parameters> Mapped(Parameters parameters, CoordinateMap map)
        => map.Switch<(Parameters Parameters, Map_parameters Map), Fin<Parameters>>(
            (parameters, new Map_parameters { kind = map.Code, sampling = map.Sampling.Code, across = map.Wrap.Across.Code, down = map.Wrap.Down.Code, reach = map.Sampling.Reach }),
            stMap: static (state, st) => state.Parameters.Record(Parameters.Of(bind => new St_map_map_parameters { map = state.Map, coordinates = bind(new TextureBinding.Pass(st.Coordinates)) })),
            offsets: static (state, offsets) => state.Parameters.Record(Parameters.Of(bind => new Offsets_map_parameters { map = state.Map, plane = bind(new TextureBinding.Pass(offsets.Plane)), gain = offsets.Gain })),
            gradient: static (state, gradient) => state.Parameters.Record(Parameters.Of(bind => new Gradient_map_parameters {
                map = state.Map, height = bind(new TextureBinding.Pass(gradient.Height)), gain = gradient.Gain,
                plane = gradient.Plane.Map(plane => bind(new TextureBinding.Pass(plane))).IfNone(new rasm_metal_table_texture()),
            })),
            composed: static (state, composed) => Mapped(state.Parameters, composed.Second).Bind(rewritten => Mapped(rewritten, composed.First)),
            planar: static (state, planar) => state.Parameters.Record(Parameters.Of(new Planar_map_parameters { map = state.Map, homography = planar.Homography })),
            reprojection: static (state, reprojection) =>
                from output in Window(reprojection.Output)
                from input in Window(reprojection.Input)
                select state.Parameters.Record(Parameters.Of(bind => new Reprojection_map_parameters {
                    map = state.Map, output = reprojection.Output.Parameters, input = reprojection.Input.Parameters, turn = reprojection.Turn,
                    output_window = output.Map(pass => bind(new TextureBinding.Pass(pass))).IfNone(default(rasm_metal_table_texture)),
                    input_window = input.Map(pass => bind(new TextureBinding.Pass(pass))).IfNone(default(rasm_metal_table_texture)),
                })),
            displacement: static (state, displacement) => Displaced(displacement.Field).Map(field => state.Parameters.Record(
                Parameters.Of(new Displacement_map_parameters { map = state.Map, center = displacement.Center, field = displacement.Field.Code }).Record(field))),
            polar: static (state, polar) => state.Parameters.Record(Parameters.Of(new Polar_map_parameters { map = state.Map, inverse = polar.Inverse.Flag, center = polar.Center })),
            shaken: static (state, shaken) => state.Parameters.Record(Parameters.Of(new Shaken_map_parameters {
                map = state.Map, shake = ParameterMaps.Map(shaken.Shake), time = shaken.Time, motion = shaken.Motion, placed = shaken.Placed,
            })));

    private static Fin<Option<PixelPass>> Window(Projection lens)
        => lens is Projection.Fitted fitted
            ? PixelExtent.Validated(int.Max(fitted.Extent.Width, fitted.Extent.Height) + 1, 4).Map(extent => Some<PixelPass>(new PixelPass.Filtered(
                new PixelPass.Kernel(new PixelKernel<Fitted_edges>(new Fitted_edges { lens = fitted.Distorted.Parameters }), [], extent), new ImageFilter.RowMinimum())))
            : Option<PixelPass>.None;

    private static Fin<Parameters> Displaced(Displacement field)
        => field.Switch(
            twirl: static twirl => Parameters.Of(ParameterMaps.Map(twirl)),
            bulge: static bulge => Parameters.Of(ParameterMaps.Map(bulge)),
            wave: static wave => Parameters.Of(new Wave_parameters {
                profile = wave.Profile.Code, count = wave.Count, wavelength = new Vector2(wave.Wavelength.Low, wave.Wavelength.High),
                amplitude = new Vector2(wave.Amplitude.Low, wave.Amplitude.High), amount = wave.Amount, direction = wave.Direction, spread = wave.Spread, shift = wave.Shift,
                has_rings = wave.Rings.IsSome.Flag, turn = wave.Rings.Map(static ring => (float)ring.Turn.Radians).IfNone(0f),
                radius = wave.Rings.Map(static ring => (float)ring.Radius).IfNone(0f), seed = wave.Seed.Parameters,
            }),
            turbulence: static turbulence => turbulence.Source.Parameters(turbulence.Time).Map(source => Parameters.Of(new Turbulence_parameters {
                source = source, amount = turbulence.Amount, seed = turbulence.Seed.Parameters,
            })),
            kaleidoscope: static kaleidoscope => Parameters.Of(ParameterMaps.Map(kaleidoscope)));

    // --- [GENERATED]

    internal static Fin<Work> Generated(PixelPass.Generated generated)
        => generated.Field.Switch(generated,
            fog: static (_, fog) =>
                from noise in fog.Variation is 0f ? default(rasm_metal_noise_source_parameters) : fog.Source.Parameters(fog.Time)
                select (Work)Kernel(
                new PixelKernel<Fog_layer>(new Fog_layer {
                    lens = fog.Lens.Parameters, noise = noise, frame = fog.Frame, seed = fog.Seed.Parameters,
                    start = fog.Extinction.Start, extinction = 1f / fog.Extinction.AttenuationLength, cutoff = fog.Extinction.Cutoff.IfNone(float.PositiveInfinity), variation = fog.Variation,
                }),
                [Table(fog.Colors.Samples.AsSpan(), fog.Encoding.Transfer), fog.Depth]),
            starfield: static (_, starfield) =>
                from nebula in starfield.NebulaDensity <= 0f ? default(rasm_metal_noise_source_parameters) : starfield.Nebula.Parameters(starfield.Time)
                select (Work)Kernel(
                new PixelKernel<Starfield_layer>(new Starfield_layer {
                    stars = starfield.Stars.Parameters, glint = s_glint, nebula = nebula,
                    frame = starfield.Frame, seed = starfield.Seed.Parameters, star_colors = (uint)starfield.StarColors.Samples.Length, star_frequency = 1f / starfield.StarScale,
                    star_falloff = starfield.StarScale / starfield.StarRadius, star_gain = float.Exp2(starfield.StarExposure), twinkle = starfield.Twinkle, twinkle_phase = starfield.TwinkleRate * (float)starfield.Time,
                    nebula_density = starfield.NebulaDensity, nebula_gain = float.Exp2(starfield.NebulaExposure),
                }),
                [Table([.. starfield.StarColors.Samples, .. starfield.NebulaColors.Samples], starfield.Encoding.Transfer)]),
            cellMeans: static (_, means) => new Work.Kernel(Parameters.NoArguments.Called(Named(means)), [means.Input]),
            mosaicCells: static (owner, mosaic) =>
                from means in CellGrid.Fit(owner.Extent, mosaic.Cell, mosaic.Cell).Means(mosaic.Input)
                select (Work)new Work.Kernel(Parameters.NoArguments.Called(Named(mosaic)), [mosaic.Input, means]),
            mosaicSites: static (_, mosaic) => Kernel(
                new PixelKernel<Mosaic_sites>(new Mosaic_sites { pitch = mosaic.Pitch, cells = mosaic.Sites.Parameters, seed = mosaic.Seed.Parameters }), [mosaic.Input]),
            halftone: static (_, halftone) => Kernel(
                new PixelKernel<Halftone_plates>(new Halftone_plates {
                    cyan = halftone.Cyan.Frame(halftone.Pitch), magenta = halftone.Magenta.Frame(halftone.Pitch), yellow = halftone.Yellow.Frame(halftone.Pitch), key = halftone.Key.Frame(halftone.Pitch),
                    luminance = halftone.Encoding.Gamut.Luminance, cross_onset = halftone.CrossOnset, spot = halftone.Spot.Code, separation = halftone.Separation.Code,
                }),
                [halftone.Input, Table(halftone.Encoding, [.. halftone.Ink.Cons(halftone.Paper.ToSeq())])]),
            glyphTiles: static (owner, tiles) =>
                    from means in CellGrid.Fit(owner.Extent, tiles.Atlas.Cell, tiles.Atlas.Cell).Means(tiles.Input)
                    let atlas = new PixelPass.Generated(tiles.Atlas.Extent, tiles.Atlas)
                    from atlasMeans in new CellGrid(tiles.Atlas.Columns, tiles.Atlas.Extent.Height / tiles.Atlas.Side).Means(atlas)
                    from ranks in PixelExtent.Validated(tiles.Atlas.Elements.Count, 1)
                    select (Work)Kernel(
                        new PixelKernel<Glyph_tiles>(new Glyph_tiles {
                            luminance = tiles.Encoding.Gamut.Luminance, coloring = tiles.Coloring.Code, saturation = tiles.Saturation, jitter = tiles.Jitter, side = (uint)tiles.Atlas.Side,
                            seed = tiles.Seed.Parameters,
                        }),
                        [
                            tiles.Input, atlas, means, new PixelPass.Kernel(new PixelKernel(typeof(KernelDispatch).Assembly, "glyph_ranks"), [atlasMeans], ranks),
                            Table(tiles.Encoding, tiles.Text, tiles.Background),
                        ]),
            depthMeters: static (_, depth) => Kernel(new PixelKernel<Depth_meters>(new Depth_meters { meters = depth.Meters }), [depth.Distances]),
            unitNormals: static (_, normals) => new Work.Kernel(Parameters.NoArguments.Called(Named(normals)), [normals.Sums]),
            referenceScene: static (_, scene) =>
                from table in PixelTable.Row([.. scene.Highlights.Bind(static highlight => Seq(new Vector4(highlight.Center, highlight.Sharpness, highlight.Intensity), new Vector4(highlight.Color, 0f))), Vector4.Zero])
                select (Work)Kernel(new PixelKernel<Reference_scene>(ParameterMaps.Map(scene.Lighting)) { Taps = table.Width, Tables = [table] }, []),
            flare: static (owner, flare) =>
                from visible in Visible(flare, owner.Extent)
                let ramps = Seq<(ColorRamp Colors, Func<Flare_spectra, Flare_ramp, Flare_spectra> Place)>(
                    (flare.Hotspot.Colors, static (held, ramp) => held with { hotspot = ramp }),
                    (flare.Starburst.Colors, static (held, ramp) => held with { starburst = ramp }),
                    (flare.Bar.Colors, static (held, ramp) => held with { bar = ramp }),
                    (flare.Ring.Colors, static (held, ramp) => held with { ring = ramp }),
                    (flare.Ghosts.Colors, static (held, ramp) => held with { ghosts = ramp }))
                select (Work)Kernel(
                new PixelKernel<Flare_layer>(new Flare_layer {
                    anchor = Anchored(flare.Anchor), streaks = flare.Starburst.Streaks.Parameters, iris = flare.Aperture.Parameters, field = flare.Field.Parameters, draws = flare.Draws.Parameters,
                    spectra = ramps.Fold((Start: 0U, Spectra: default(Flare_spectra)), static (held, row) => (uint)row.Colors.Samples.Length switch {
                        var count => (held.Start + count, row.Place(held.Spectra, new Flare_ramp { first = held.Start, count = count, offset = row.Colors.Sampling.Offset })),
                    }).Spectra,
                    frame = flare.Frame, hotspot_gain = Gain(flare.Hotspot.Exposure), hotspot_size = flare.Hotspot.Size, hotspot_band = flare.Hotspot.Band,
                    starburst_gain = Gain(flare.Starburst.Exposure), starburst_length = flare.Starburst.Length, starburst_density = flare.Starburst.Density,
                    starburst_sharpness = flare.Starburst.Sharpness, shimmer = flare.Starburst.Shimmer, bar_gain = Gain(flare.Bar.Exposure), bar_length = flare.Bar.Length,
                    bar_thickness = flare.Bar.Thickness, bar_turn = double.SinCos(flare.Bar.Angle.Radians) switch { var (sine, cosine) => new Vector2((float)sine, (float)cosine) },
                    ring_gain = Gain(flare.Ring.Exposure), ring_radius = flare.Ring.Radius, ring_width = flare.Ring.Width, ring_band = flare.Ring.Band,
                    ring_magnification = flare.Ring.Magnification, ghost_gain = Gain(flare.Ghosts.Exposure), ghost_size = flare.Ghosts.Size, ghost_first = flare.Ghosts.First,
                    ghost_last = flare.Ghosts.Last, ghost_variation = flare.Ghosts.Variation, ghost_softness = flare.Ghosts.Softness, ghost_count = flare.Ghosts.Count, fringe = flare.Fringe,
                }) { Taps = flare.Ghosts.Exposure.IsSome ? 1L + int.Max(flare.Ghosts.Count, 0) : 1L },
                [
                    Table([.. ramps.Bind(static row => toSeq(row.Colors.Samples))], flare.Encoding.Transfer),
                    visible,
                ]),
            rays: static (owner, rays) => Kernel(
                new PixelKernel<Ray_march>(new Ray_march { anchor = Anchored(rays.Anchor), seed = rays.Seed.Parameters, reach = rays.Reach, jitter = rays.Jitter, gain = rays.Gain }) {
                    Taps = (long)rays.Reach + 1L,
                },
                [
                    rays.Occluders.Match(
                        Some: PixelPass (depth) => new PixelPass.Kernel(new PixelKernel<Ray_occlusion>(new Ray_occlusion { anchor = Anchored(rays.Anchor) }), [rays.Light, depth], owner.Extent),
                        None: () => rays.Light),
                    Table(rays.Encoding, rays.Tint),
                ]),
            normals: static (_, normals) => new Work.Kernel(NormalDispatch(normals)),
            tiled: static (_, tiled) => new Work.Kernel(Parameters.Of(bind => new rasm_metal_tiled_parameters {
                tile = bind(new TextureBinding.Pass(tiled.Tile)), frame = tiled.Frame, has_seed = tiled.Seed.IsSome.Flag, seed = tiled.Seed.Map(static seed => seed.Parameters).IfNone(new rasm_metal_seed_parameters()),
            }).Called(Named(tiled))),
            spectral: static (owner, spectral) => new Work.Speckled(spectral, owner.Extent),
            distance: static (_, distance) => Postfix(distance.Field, distance.Frame) switch {
                var program => Fielded(program, static header => Parameters.Of(header)).Map<Work>(parameters => new Work.Kernel(parameters.Called(Named(distance)) with { WorkUnits = program.Steps.Count })),
            },
            focus: static (_, focus) => Postfix(focus.Region, focus.Frame) switch {
                var program => Fielded(program, header => Parameters.Of(new rasm_metal_focus_parameters { program = header, feather = focus.Feather, power = focus.Power, cap = focus.Cap }))
                    .Map<Work>(parameters => new Work.Kernel(parameters.Called(Named(focus)) with { WorkUnits = program.Steps.Count })),
            },
            spread: static (owner, spread) => spread.Function.Switch<(PixelExtent Extent, ProceduralField.Spread Field), Work>((owner.Extent, spread),
                veiling: static (held, veiling) => new Work.Veiled(held.Field, veiling, held.Extent),
                diffraction: static (held, diffraction) => new Work.Diffracted(diffraction, held.Extent),
                bokeh: static (held, bokeh) => new Work.Kernel(
                    Parameters.Of(new rasm_metal_spread_bokeh_parameters { iris = bokeh.Iris.Parameters, fringe = (float)bokeh.Fringe, radii = bokeh.Radii }).Called(Named(held.Field, bokeh)))),
            surface: static (_, surface) => new Work.Kernel(surface.Glass.Switch(new Surface_parameters { scale = surface.Scale, time = surface.Time, seed = surface.Seed.Parameters },
                raindrops: static (parameters, drops) => Parameters.Of(ParameterMaps.Map(drops) with { surface = parameters }),
                blocks: static (parameters, _) => Parameters.Of(parameters),
                canvas: static (parameters, _) => Parameters.Of(parameters),
                frosted: static (parameters, frosted) => Parameters.Of(new Surface_frosted_parameters { surface = parameters, octaves = frosted.Octaves.Parameters }),
                tinyLens: static (parameters, _) => Parameters.Of(parameters)).Called(Named(surface, surface.Glass))),
            glyphs: static (owner, glyphs) => Fault.Unless(owner.Extent == glyphs.Extent, MetalReason.Mismatch, (owner.Extent, glyphs.Extent))
                .Map<Work>(_ => new Work.Glyphs(glyphs)),
            noise: static (_, noise) => noise.Source.Parameters(noise.Time).Map<Work>(source => new Work.Kernel(
                Parameters.Of(new rasm_metal_noise_parameters { source = source, frame = noise.Frame, seed = noise.Seed.Parameters }).Called(Named(noise)))),
            stMap: static (_, stMap) => Mapped(Parameters.NoArguments, stMap.Map).Map<Work>(map =>
                new Work.Kernel(Parameters.Of(new St_map_parameters { width = (uint)stMap.Source.Width, height = (uint)stMap.Source.Height }).Record(map)
                    .Called(Named(stMap)) with { WorkUnits = WorkUnitsOf(stMap.Map) })),
            noiseLayer: static (_, layer) =>
                from noise in layer.Source.Parameters(layer.Time)
                from warp in layer.Warp is 0f ? default(rasm_metal_noise_source_parameters) : (layer.Source with { Basis = layer.WarpBasis }).Parameters(layer.Time)
                let vortex = layer.Vortex.IfNone(VortexField.Default)
                select (Work)Kernel(
                    new PixelKernel<Noise_layer>(new Noise_layer {
                        noise = noise, warp_basis = warp,
                        frame = layer.Frame, seed = layer.Seed.Parameters, colors = (uint)layer.Colors.Samples.Length, warp = layer.Warp, has_vortex_shape = layer.Vortex.IsSome.Flag,
                        arms = vortex.Arms, twist = (float)vortex.Twist.Revolutions, radius = vortex.Radius, tunnel = vortex.Tunnel, turns = vortex.Turns(layer.Time),
                        envelope_reciprocal = layer.Envelope.Map(static envelope => Vector2.One / new Vector2(envelope.Width, envelope.Height)).IfNone(Vector2.Zero),
                        has_extinction = layer.Extinction.IsSome.Flag, extinction = layer.Extinction.IfNone(0f),
                    }),
                    [Table([.. layer.Colors.Samples, .. layer.Glow.ToSeq().Bind(static ramp => toSeq(ramp.Samples))], layer.Encoding.Transfer)]),
            particles: static (owner, particles) => Particled(particles, owner.Extent),
            filmDamage: static (owner, damage) => Kernel(
                new PixelKernel<Damage_marks>(new Damage_marks {
                    specks = Spotted(damage.Specks), dirt = Spotted(damage.Dirt), blotches = Spotted(damage.Blotches), scratches = ParameterMaps.Map(damage.Scratches),
                    scratch_count = damage.ScratchCount, scratch_width = damage.ScratchWidth, scratch_drift = damage.ScratchDrift, hairs = ParameterMaps.Map(damage.Hairs),
                    hair_share = damage.HairCount * damage.HairLength * damage.HairLength / ((float)owner.Extent.Width * owner.Extent.Height), hair_width = damage.HairWidth, hair_length = damage.HairLength,
                    hair_curl = damage.HairCurl, hair_drift = damage.HairDrift, strand_octaves = NoiseBasis.Perlin.Default.Noise.Octaves.Parameters,
                    site_octaves = NoiseBasis.Perlin.Plain.Noise.Octaves.Parameters, site_exponent = NoiseBasis.Voronoi.Default.Noise.Exponent,
                    site_randomness = NoiseBasis.Voronoi.Default.Noise.Randomness,
                }) { Tables = [s_quadrature] },
                [damage.Input]),
            flicker: static (_, flicker) => Kernel(
                new PixelKernel<Flicker_gain>(new Flicker_gain {
                    depth = flicker.Depth, position = flicker.Position, octaves = NoiseBasis.Perlin.Default.Noise.Octaves.Parameters, seed = flicker.Seed.Parameters,
                }),
                [flicker.Input]),
            rampGradient: static (_, gradient) => Kernel(
                new PixelKernel<Ramp_gradient>(new Ramp_gradient { frame = gradient.Frame, extent = gradient.Extent, kind = gradient.Kind.Code }), Summed(gradient.Colors, gradient.Encoding, WaveProfile.Saw)),
            stripes: static (_, stripes) => Kernel(
                new PixelKernel<Stripe_layer>(new Stripe_layer {
                    frame = stripes.Frame, bend = double.SinCos(stripes.Bend.Radians) switch { var (sine, cosine) => new Vector2((float)cosine, (float)sine) },
                    wavelength = stripes.Wavelength, start = stripes.Start,
                }),
                Summed(stripes.Colors, stripes.Encoding, stripes.Profile)),
            cornerColors: static (_, corners) => new Work.Kernel(
                Parameters.NoArguments.Called(Named(corners)), [Table(corners.Encoding, corners.TopLeft, corners.TopRight, corners.BottomRight, corners.BottomLeft)]),
            grid: static (_, grid) => Kernel(
                new PixelKernel<Grid_layer>(new Grid_layer {
                    frame = grid.Frame, seed = grid.Seed.Parameters, pattern = grid.Pattern.Code, row_height = grid.Lattice.RowHeight, brick_width = grid.Lattice.BrickWidth, offset = grid.Lattice.Offset,
                    offset_frequency = grid.Lattice.OffsetFrequency, squash = grid.Lattice.Squash, squash_frequency = grid.Lattice.SquashFrequency, mortar_size = grid.Lattice.MortarSize,
                    band = grid.Lattice.Band,
                }),
                [Table(grid.Encoding, grid.Line, grid.Cell, grid.Alternate)]),
            shapeLayer: static (_, shape) => Kernel(
                new PixelKernel<Shape_layer>(new Shape_layer {
                    frame = shape.Frame, gate = s_shapeGate, seed = shape.Seed.Parameters, band = shape.Band, outline_offset = shape.OutlineOffset, outline_width = shape.OutlineWidth,
                    roughness = shape.Roughness, inverted = shape.Inverted.Flag,
                }),
                [shape.Distances, Table(shape.Encoding, [.. shape.Outline.Cons(shape.Fill.ToSeq())])]),
            bolt: static (_, bolt) =>
                from paths in PixelExtent.Validated((1 << ProceduralField.Bolt.Levels) + 1, int.CreateSaturating(1L + bolt.Branches))
                select (Work)Kernel(new PixelKernel<Bolt_field>(new Bolt_field { frame = bolt.Frame }), [new PixelPass.Kernel(new PixelKernel<Bolt_path>(ParameterMaps.Map(bolt)), [], paths)]),
            glitchOffsets: static (_, offsets) => Kernel(new PixelKernel<Glitch_offsets>(ParameterMaps.Map(offsets)), []),
            glitchCorruption: static (_, corruption) => Kernel(new PixelKernel<Glitch_corruption>(ParameterMaps.Map(corruption)), [corruption.Planes]),
            videoSync: static (_, sync) =>
                from table in PixelTable.Row(sync.JitterTaps.IsDefault ? [] : [.. sync.JitterTaps.Select(static tap => new Vector4((float)tap, 0f, 0f, 0f))])
                select (Work)Kernel(new PixelKernel<Video_sync>(ParameterMaps.Map(sync)) { Taps = table.Width, Tables = [table] }, []))
        .Map(work => work is Work.Kernel kernel ? kernel with { Extent = Some(generated.Extent) } : work);

    internal static KernelDispatch NormalDispatch(ProceduralField.Normals normals)
        => Parameters.Of(new rasm_metal_normals_parameters { seed = normals.Seed.Parameters, has_lines = normals.Lines.IsSome.Flag, lines = normals.Lines.IfNone(0) }).Called(Named(normals));

    private static Fin<Work> Particled(ProceduralField.Particles particles, PixelExtent extent) {
        Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> lattices = particles.Lattices(extent);
        return from motes in PixelExtent.Validated(int.CreateSaturating(lattices.Sum(static held => (double)held.Window.Z * held.Window.W)), ((extent.Height - 1) / ProceduralField.Particles.Band) + 1)
               from lattice in PixelTable.Row(lattices.Bind(static held => Seq(held.Window, held.Travel, held.Slice)).AsSpan())
               from nodes in PixelTable.Row([.. particles.Nodes.Map(static node => new Vector4(node, 0f, 0f))])
               let parameters = new Particle_layer {
                   wind = particles.Wind.Parameters, glint = s_glint, cells = Celled(particles.Cells) with { disc = particles.Aperture.Parameters }, seed = particles.Seed.Parameters,
                   velocity = particles.Velocity, time = (float)particles.Time, shutter = (float)particles.Shutter, depth = particles.Depth, focal = (float)particles.Focal, defocus = particles.Defocus,
                   turbulence = particles.Turbulence, eddy = particles.Eddy, evolution = particles.Evolution, radiance = particles.Radiance.Map(static exposure => float.Exp2(exposure)).IfNone(0f),
                   incandescence = particles.Incandescence, fade = particles.Fade, fringe = particles.Fringe, twinkle = particles.Twinkle, twinkle_rate = particles.TwinkleRate,
                   band = ProceduralField.Particles.Band, covering = particles.Covering.Flag,
                   colors_count = (uint)particles.Colors.Samples.Length, coating_count = (uint)particles.Coating.Samples.Length, glow_count = (uint)particles.Glow.Samples.Length,
               }
               select (Work)Kernel(
                   new PixelKernel<Particle_layer>(parameters) { Taps = (long)motes.Width * (nodes.Width + 1), Tables = [lattice, nodes, s_quadrature] },
                   [
                       new PixelPass.Sorted(new PixelPass.Kernel(
                           new PixelKernel<Dust_field>(new Dust_field { particles = parameters, width = (uint)extent.Width, height = (uint)extent.Height }) { Taps = lattices.Count, Tables = [lattice] }, [],
                           motes), s_descending),
                       Table([.. particles.Colors.Samples, .. particles.Coating.Samples, .. particles.Glow.Samples], particles.Encoding.Transfer),
                   ]);
    }

    private static Fin<PixelPass> Visible(ProceduralField.Flare flare, PixelExtent extent)
        => flare.Occluders.Match(
            Some: depth => {
                float radius = (float)((double)flare.Hotspot.Size * extent.ShortSide);
                int side = int.CreateSaturating((2d * float.Ceiling(radius)) + 2d);
                return PixelExtent.Validated(side, side).Map<PixelPass>(size => new PixelPass.Measured(
                    new PixelPass.Kernel(new PixelKernel<Flare_occlusion>(new Flare_occlusion { anchor = Anchored(flare.Anchor), radius = radius }), [depth], size),
                    new Measurement.Luminance(FrameStatistic.MeanColor, flare.Encoding.Gamut)));
            },
            None: static () => s_seen);

    private static Anchor_parameters Anchored(LightAnchor anchor)
        => anchor.Switch(
            screen: static screen => new Anchor_parameters { position = screen.Position },
            projected: static projected => new Anchor_parameters { camera = projected.Camera.Parameters, target = projected.Target, projected = 1u });

    private static float Gain(Option<float> exposure) => exposure.Map(static held => float.Exp2(held)).IfNone(0f);

    private static Spot_parameters Spotted(SpotMarks spots) => new() { mark = ParameterMaps.Map(spots.Mark), cells = Celled(spots.Cells) };

    private static Cell_parameters Celled(PointCells cells)
        => new() {
            spacing = cells.Spacing, density = cells.Density, size = cells.Size, variation = cells.Variation, spread = cells.Spread, softness = cells.Softness, randomness = PointCells.Randomness,
            largest = PointCells.Largest, disc = s_disc,
        };

    // --- [TABLES]

    private static readonly ConditionalWeakTable<ColorRamp, StrongBox<(PixelPass Colors, TextureBinding.Texels Opacity)>> s_ramps = [];
    private static readonly ConditionalWeakTable<AcesRendering, StrongBox<(Aces_rendering Rendering, TextureBinding.Pass Tables)>> s_aces = [];
    private static readonly Seq<HueCurveKind> s_hues = toSeq(HueCurveKind.Items.OrderBy(static kind => kind.Code)).Strict();
    private static readonly PixelExtent s_texel = PixelExtent.Validated(1, 1).ThrowIfFail();
    private static readonly PixelExtent s_acesColumns = PixelExtent.Validated(362, 2).ThrowIfFail();
    private static readonly PixelExtent s_rampBins = PixelExtent.Validated(64, 64).ThrowIfFail();
    private static readonly PixelExtent s_rampBlocks = PixelExtent.Validated(8, 8).ThrowIfFail();
    private static readonly PixelPass s_seen =
        PixelFrame.Row([new Vector4(1f, 0f, 0f, 1f)]).Map(static PixelPass (row) => new PixelPass.Data(new ImageSource.Frame(row))).ThrowIfFail();
    private static readonly PixelTable s_quadrature = PixelTable.Row([.. Iris.Quadrature.Select(static node => new Vector4(node, 0f, 0f))]).ThrowIfFail();
    private static readonly SortOrder s_descending = SortOrder.Keyed.Validated(0, @descending: true).ThrowIfFail();
    private static readonly rasm_metal_iris_parameters s_disc = Iris.Create(3, 0d, 1d, 0d, 1d).Parameters;
    private static readonly rasm_metal_noise_source_parameters s_glint =
        new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, NoiseBasis.Perlin.Plain.Noise.Octaves, 0f, Fractal.Fbm, 0f, 1f)).Parameters;
    private static readonly rasm_metal_noise_source_parameters s_shapeGate =
        new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, Octaves.Create(15f, 0.9f, 2f), 1.9f, Fractal.RidgedMultifractal, 0f, 74.5f)).Parameters;

    internal static PixelPass Lit(SignalLight light)
        => new PixelPass.Point(new PixelPass.Kernel(new PixelKernel<Signal_color>(new Signal_color { color = new Vector4(light.Linear.AsVector3(), 1f) }), [], s_texel), light.Encoding);

    internal static Seq<PixelPass> Lights(ImageFilter filter)
        => filter.Switch(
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

    private static PixelPass Table(ReadOnlySpan<Vector4> lights, Transfer signal)
        => PixelFrame.Row(lights).Map(PixelPass (row) => new PixelPass.Data(new ImageSource.Frame(row)) switch {
            var straight => new PixelPass.Point(straight.Opaque, signal.Encode).WithAlpha(straight),
        }).ThrowIfFail();

    private static PixelPass Table(ColorEncoding encoding, params ReadOnlySpan<Unicolour> colors)
        => Table([.. toSeq(colors.ToArray()).Map(encoding.Gamut.Linear)], encoding.Transfer);

    private static Seq<PixelPass> Summed(ColorRamp ramp, ColorEncoding encoding, WaveProfile profile) {
        PixelPass bins = new PixelPass.Kernel(
            new PixelKernel<Ramp_bins>(new Ramp_bins { profile = profile.Code, offset = ramp.Sampling.Offset }),
            [Table(ramp.Samples.AsSpan(), encoding.Transfer)], s_rampBins);
        PixelPass within = new PixelPass.Filtered(bins, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: true));
        PixelPass totals = new PixelPass.Kernel(new PixelKernel(typeof(KernelDispatch).Assembly, "ramp_totals"), [bins, within], s_rampBlocks);
        return [bins, within, totals, new PixelPass.Filtered(totals, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false))];
    }

    private static TextureBinding.Texels Texels(ReadOnlyMemory2D<float> values)
        => new([.. Enumerable.Range(0, values.Height).SelectMany(row => values.Span.GetRowSpan(row).ToArray()).Select(static value => new Vector4(value, 0f, 0f, 0f))], values.Width);

    private static (PixelPass Colors, TextureBinding.Texels Opacity) Ramped(ColorRamp ramp)
        => s_ramps.GetValue(ramp, static held => new(PixelFrame.Row([.. held.Samples.Select(static sample => new Vector4(sample.AsVector3(), 1f))]).Map(row => (
            (PixelPass)new PixelPass.Data(new ImageSource.Frame(row)),
            new TextureBinding.Texels([.. held.Samples.Select(static sample => new Vector4(sample.W, 0f, 0f, 0f))], held.Samples.Length))).ThrowIfFail())).Value;

    private static TextureBinding.Texels Zones(Seq<ToneZone> zones)
        => Rows(zones.Bind(static zone => Seq(zone.Red, zone.Green, zone.Blue, zone.Master)).Map(static curve => curve.Switch(
            identity: static curve => Seq(new Vector4((float)curve.Code, 0f, 0f, 0f), Vector4.Zero) + Knots(None),
            forward: static forward => Seq(new Vector4((float)forward.Code, 0f, 0f, 0f), Vector4.Zero) + Knots(Some(forward.Knots)),
            inverse: static inverse => Seq(new Vector4((float)inverse.Code, inverse.Anchor, inverse.Gain, 0f), Vector4.Zero) + Knots(Some(inverse.Knots)),
            tailed: static tailed => Seq(new Vector4((float)tailed.Code, tailed.Below.Anchor, tailed.Below.Gain, 0f), new Vector4(tailed.Start, tailed.Quadratic, tailed.Linear, tailed.Constant))
                + Knots(Some(tailed.Below.Knots)))));

    private static TextureBinding.Texels Knotted(Seq<Option<CurveKnots>> curves) => Rows(curves.Map(Knots));

    private static Seq<Vector4> Knots(Option<CurveKnots> knots)
        => knots.Match(
            Some: static curve => new Vector4(curve.X.Length, curve.Period.IfNone(0f), curve.Period.IsSome ? 1f : 0f, 0f)
                .Cons(toSeq(Range(0, curve.X.Length)).Map(knot => new Vector4(curve.X[knot], curve.Y[knot], curve.Slopes[knot], 0f))),
            None: static () => Seq(Vector4.Zero));

    private static TextureBinding.Texels Rows(Seq<Seq<Vector4>> rows)
        => rows.Map(static row => row.Count).Max(1) switch {
            var width => new TextureBinding.Texels([.. rows.Bind(row => row + toSeq(Enumerable.Repeat(Vector4.Zero, width - row.Count)))], width),
        };

    // --- [PARAMETERS]

    private static (Aces_rendering Rendering, TextureBinding.Pass Tables) Rendered(AcesRendering rendering)
        => s_aces.GetValue(rendering, static held => AcesTables(held) switch {
            var tables => new((tables, new TextureBinding.Pass(new PixelPass.Kernel(new PixelKernel<Aces_rendering>(tables), [], s_acesColumns)))),
        }).Value;

    private static Aces_rendering AcesTables(AcesRendering rendering) {
        const int Hues = 360;
        const float ReferenceLuminance = 100f;
        const float Background = 20f;
        const float SurroundC = 0.59f;
        const float SurroundNc = 0.9f;
        const float ConeExponent = 0.42f;
        const float ConeOffset = 0.2713f * ReferenceLuminance;
        const float ConeScale = 4f * ReferenceLuminance;
        const float SceneGray = 0.18f;
        const float TonescaleContrast = 1.15f;
        const float TonescaleFlare = 0.04f;
        const float GrayLuminance = 10.013f;
        const float GrayShift = 0.14f;
        const float RoofLow = 128f;
        const float RoofHigh = 896f;
        const float St2084Peak = 10000f;
        const float ChromaCompress = 2.4f;
        const float ChromaCompressFactor = 3.3f;
        const float ChromaExpand = 1.3f;
        const float ChromaExpandFactor = 0.69f;
        const float ChromaExpandThreshold = 0.5f;
        const float FocusDistance = 1.35f;
        const float FocusScaling = 1.75f;
        const float Field = 5f * ReferenceLuminance;
        const float C = ConeScale * 43f * SurroundNc;

        static Vector3 CompressedVec(Vector3 value)
            => new(Compressed(value.X), Compressed(value.Y), Compressed(value.Z));

        static float Compressed(float value) {
            float response = float.Pow(float.Abs(value), ConeExponent);
            return float.CopySign(response / (ConeOffset + response), value);
        }

        float k4 = float.Pow(1f / (Field + 1f), 4f);
        float adaptation = (0.2f * k4 * Field) + (0.1f * (1f - k4) * (1f - k4) * float.Pow(Field, 1f / 3f));
        float white = Compressed(adaptation);
        float gamma = SurroundC * (1.48f + float.Sqrt(Background / ReferenceLuminance));

        float Lightness(float luminance)
            => float.CopySign(ReferenceLuminance * float.Pow(Compressed(float.Abs(luminance) * adaptation / ReferenceLuminance) / white, gamma), luminance);

        float a = 1f / ((2f + 1f + (1f / 20f)) * white);
        Vector3 col0 = new(2f * a, C, C / 9f);
        Vector3 col1 = new(a, -12f / 11f * C, C / 9f);
        Vector3 col2 = new(a / 20f, C / 11f, -2f / 9f * C);
        Matrix4x4 aabMatrix = new(
            col0.X, col0.Y, col0.Z, 0f,
            col1.X, col1.Y, col1.Z, 0f,
            col2.X, col2.Y, col2.Z, 0f,
            0f, 0f, 0f, 1f);
        _ = Matrix4x4.Invert(aabMatrix, out Matrix4x4 invAab);
        Vector3 invCol0 = new(invAab.M11, invAab.M12, invAab.M13);
        Vector3 invCol1 = new(invAab.M21, invAab.M22, invAab.M23);
        Vector3 invCol2 = new(invAab.M31, invAab.M32, invAab.M33);

        float peak = (float)rendering.Peak.Nits.ToDouble();
        float ceiling = peak / ReferenceLuminance;
        float hit = float.Lerp(RoofLow, RoofHigh, float.Log(ceiling) / float.Log(St2084Peak / ReferenceLuminance));
        float m1 = 0.5f * (ceiling + float.Sqrt(ceiling * (ceiling + (4f * TonescaleFlare))));
        float gray = GrayLuminance / ReferenceLuminance * (1f + (float.Log2(ceiling) * GrayShift));
        float lifted = float.Pow(0.5f * (gray + float.Sqrt(gray * (gray + (4f * TonescaleFlare)))) / (m1 / float.Pow(hit / m1 / ((hit / m1) + 1f), TonescaleContrast)), 1f / TonescaleContrast);
        float weight = SceneGray / (-(m1 * lifted) / (lifted - 1f));
        float u2 = float.Pow(hit / m1 / ((hit / m1) + weight), TonescaleContrast);
        float logPeak = float.Log10(ceiling);
        float limitJ = Lightness(peak);
        float forwardLimit = 8f * hit;

        static rasm_metal_packed_float3x3 Matrix3(Vector3 c0, Vector3 c1, Vector3 c2) => new() { c0 = c0, c1 = c1, c2 = c2 };

        static Matrix4x4 ScaledRows(Matrix4x4 m, float scale) => new(
            m.M11 * scale, m.M12 * scale, m.M13 * scale, 0f,
            m.M21 * scale, m.M22 * scale, m.M23 * scale, 0f,
            m.M31 * scale, m.M32 * scale, m.M33 * scale, 0f,
            0f, 0f, 0f, 1f);

        static rasm_metal_packed_float3x3 PackedRows(Matrix4x4 m)
            => Matrix3(new Vector3(m.M11, m.M12, m.M13), new Vector3(m.M21, m.M22, m.M23), new Vector3(m.M31, m.M32, m.M33));

        Matrix4x4 reachToCone = ScaledRows(AcesRendering.ReachToCone, adaptation);
        Matrix4x4 limitToCone = ScaledRows(rendering.LimitToCone, adaptation);

        static Vector3 TransformVec(Matrix4x4 m, Vector3 v)
            => new((m.M11 * v.X) + (m.M21 * v.Y) + (m.M31 * v.Z), (m.M12 * v.X) + (m.M22 * v.Y) + (m.M32 * v.Z), (m.M13 * v.X) + (m.M23 * v.Y) + (m.M33 * v.Z));

        float HueOf(Matrix4x4 toCone, Vector3 rgb) {
            Vector3 aab = TransformVec(aabMatrix, CompressedVec(TransformVec(toCone, rgb)));
            return aab.X <= 0f ? 0f : (float.Atan2(aab.Z, aab.Y) * (180f / MathF.PI)) switch {
                < 0f and var hue => hue + Hues,
                var hue => hue,
            };
        }

        float achromatic = float.Pow(limitJ / ReferenceLuminance, 1f / gamma);
        Vector3[] corners = [
            new(1f, 0f, 0f), new(1f, 1f, 0f), new(0f, 1f, 0f), new(0f, 1f, 1f), new(0f, 0f, 1f), new(1f, 0f, 1f),
        ];
        float Reach(Vector3 corner, float lo, float hi, int remaining)
            => (0.5f * (lo + hi), remaining > 0 && hi - lo > 1e-3f) switch {
                (var mid, false) => mid,
                (var mid, true) when TransformVec(aabMatrix, CompressedVec(TransformVec(reachToCone, corner * mid))).X < achromatic => Reach(corner, mid, hi, remaining - 1),
                (var mid, true) => Reach(corner, lo, mid, remaining - 1),
            };
        float[] sorted = [.. corners.SelectMany(corner => new[] {
            HueOf(reachToCone, corner * Reach(corner, 0f, forwardLimit, 40)),
            HueOf(limitToCone, corner * ceiling),
        }).Distinct().Order()];
        int first = sorted[0] is 0f ? 0 : 1;
        Seq<int> counts = toSeq(sorted).Fold((Counts: Seq<int>(), Last: -1), (held, hue) =>
            int.Min(int.Max((int)float.Round(hue, MidpointRounding.AwayFromZero), held.Last is -1 ? first : held.Last), Hues - 1) switch {
                var nearest when nearest != held.Last => (held.Counts.Add(nearest), nearest),
                var nearest when held.Counts.Count >= 2 && held.Counts[^2] != held.Counts[^1] - 1 => (held.Counts.Init.Add(held.Counts[^1] - 1).Add(nearest), nearest),
                var nearest => (held.Counts.Add(int.Min(nearest + 1, Hues - 1)), nearest + 1),
            }).Counts;

        Aces_rendering result = new() {
            aab_from_cone = Matrix3(col0, col1, col2),
            cone_from_aab = Matrix3(invCol0, invCol1, invCol2),
            reach_to_cone = PackedRows(reachToCone),
            reach_from_cone = PackedRows(ScaledRows(AcesRendering.ReachFromCone, 1f / adaptation)),
            limit_to_cone = PackedRows(limitToCone),
            limit_from_cone = PackedRows(ScaledRows(rendering.LimitFromCone, 1f / adaptation)),
            adaptation = adaptation,
            white = white,
            gamma = gamma,
            ceiling = ceiling,
            forward_limit = forwardLimit,
            inverse_limit = ceiling / u2,
            s2 = weight * m1,
            m2 = m1 / u2,
            limit_j = limitJ,
            mid_j = Lightness(gray * ReferenceLuminance),
            saturation = float.Max(0.2f, ChromaExpand - (ChromaExpand * ChromaExpandFactor * logPeak)),
            saturation_threshold = ChromaExpandThreshold / peak,
            compression = ChromaCompress + (ChromaCompress * ChromaCompressFactor * logPeak),
            chroma_scale = float.Pow(0.03379f * peak, 0.30596f) - 0.45135f,
            focus_distance = FocusDistance + (FocusDistance * FocusScaling * logPeak),
            lower_hull_gamma_inverse = 1f / (1.14f + (0.07f * logPeak)),
            nominal_length = (uint)sorted.Length,
        };
        sorted.CopyTo(result.nominal_hues);
        ((ReadOnlySpan<int>)[.. counts]).CopyTo(result.nominal_counts);
        return result;
    }

    private static Monotonic_span_parameters Spanned(Option<CurveInversion> inversion, int channel)
        => inversion.Map(held => held.Channels[channel]).Map(static span => new Monotonic_span_parameters { rising = span.Rising.Flag, start = span.Start, end = span.End }).IfNone(new Monotonic_span_parameters());

    private static Range_parameters Ranged(ColorTransform.Range range)
        => range.Minimum.Match(
            Some: bottom => range.Maximum.Match(
                Some: top => (top.In - bottom.In) switch { 0f => 0f, var span => (top.Out - bottom.Out) / span } switch {
                    var gain => new Range_parameters {
                        gain = gain, offset = bottom.Out - (bottom.In * gain), low = range.Clamps ? float.MinNumber(bottom.Out, top.Out) : float.NegativeInfinity,
                        high = range.Clamps ? float.MaxNumber(bottom.Out, top.Out) : float.PositiveInfinity,
                    },
                },
                None: () => new Range_parameters { gain = 1f, offset = bottom.Out - bottom.In, low = bottom.Out, high = float.PositiveInfinity }),
            None: () => range.Maximum.Match(
                Some: static top => new Range_parameters { gain = 1f, offset = top.Out - top.In, low = float.NegativeInfinity, high = top.Out },
                None: static () => new Range_parameters { gain = 1f, low = float.NegativeInfinity, high = float.PositiveInfinity }));

    private static Vector3 Directed(CdlStyle style, Vector3 factor) => style.Forward ? factor : Vector3.One / Vector3.MaxNumber(factor, new Vector3(0.01f));

    private static Vector3 Wheel(GradingRgbm wheel) => new Vector3(wheel.Red, wheel.Green, wheel.Blue) * wheel.Master;

    private static Dither_parameters Thresholded(ThresholdMap thresholds, Func<TextureBinding, rasm_metal_table_texture> bind)
        => new() {
            thresholds = thresholds.Switch(bind,
                rounding: static (_, _) => new rasm_metal_table_texture(),
                ordered: static (bound, ordered) => bound(Texels(ordered.Thresholds)),
                whiteNoise: static (_, _) => new rasm_metal_table_texture(),
                blueNoise: static (bound, _) => bound(new TextureBinding.Pass(ThresholdMap.BlueNoise.Texture))),
        };

    private static Dither_parameters Diffused(DiffusionKernel diffusion, Func<TextureBinding, rasm_metal_table_texture> bind) => new() { weights = bind(Texels(diffusion.Weights)), offset = diffusion.Offset };

    private static rasm_metal_table_texture Read(ColorTransform.Photoreceptor receptor, FrameStatistic statistic, PixelPass input, Func<TextureBinding, rasm_metal_table_texture> bind)
        => receptor.Statistics.Find(read => ReferenceEquals(read, statistic)).Map(read => bind(Statistic(input, read, receptor.Working))).IfNone(new rasm_metal_table_texture());

    private static Parameters Shaped(ColorTransform.ToneCurve curve, PixelPass input)
        => curve.Shape.Switch((ToneCurve: new Tone_curve_parameters { preserve_hue = curve.PreserveHue }, Input: input),
            sigmoid: static (state, sigmoid) => Parameters.Of(new Tone_curve_sigmoid_parameters {
                tone_curve = state.ToneCurve, white = sigmoid.White, offset = sigmoid.Offset, exponent = sigmoid.Exponent, skew = sigmoid.Skew, middle_gray = Metering.MiddleGray,
            }),
            segmented: static (state, segmented) => Parameters.Of(ParameterMaps.Map(segmented) with { tone_curve = state.ToneCurve }),
            drago: static (state, drago) => Parameters.Of(bind => Leveled(drago.White, state.Input, bind) switch {
                var white => new Tone_curve_drago_parameters { statistic = white.Statistic, tone_curve = state.ToneCurve, white = white.Value, bias = drago.Bias, scale = drago.Scale },
            }),
            reinhard: static (state, _) => Parameters.Of(state.ToneCurve),
            reinhardExtended: static (state, extended) => Parameters.Of(bind => Leveled(extended.White, state.Input, bind) switch {
                var white => new Tone_curve_reinhard_extended_parameters { statistic = white.Statistic, tone_curve = state.ToneCurve, white = white.Value },
            }),
            hable: static (state, hable) => Parameters.Of(bind => Leveled(hable.White, state.Input, bind) switch {
                var white => new Tone_curve_hable_parameters {
                    statistic = white.Statistic, tone_curve = state.ToneCurve, white = white.Value, a = hable.A, b = hable.B, c = hable.C, d = hable.D, e = hable.E, f = hable.F,
                },
            }));

    private static (rasm_metal_table_texture Statistic, float Value) Leveled(WhiteLevel level, PixelPass input, Func<TextureBinding, rasm_metal_table_texture> bind)
        => level.Switch((Input: input, Bind: bind),
            @fixed: static (_, held) => (default(rasm_metal_table_texture), held.Value),
            measured: static (state, measured) => (state.Bind(Statistic(state.Input, measured.Statistic, measured.Working)), 0f));

    private static TextureBinding.Pass Statistic(PixelPass input, FrameStatistic statistic, Gamut working) => new(new PixelPass.Measured(input, new Measurement.Luminance(statistic, working)));

    // --- [FIELDS]

    private static Fin<Parameters> Fielded((Seq<rasm_metal_field_instruction_parameters> Steps, int Depth) program, Func<rasm_metal_field_program_parameters, Parameters> record)
        => Fault.Unless(program.Depth <= (int)rasm_metal_field_limit.stack, MetalReason.Overflow, (program.Depth, rasm_metal_field_limit.stack))
            .Map(_ => record(new rasm_metal_field_program_parameters { count = (uint)program.Steps.Count, depth = (uint)program.Depth }).Record(program.Steps.Map(static step => Parameters.Of(step))));

    private static (Seq<rasm_metal_field_instruction_parameters> Steps, int Depth) Joined(
        (Seq<rasm_metal_field_instruction_parameters> Steps, int Depth) first, (Seq<rasm_metal_field_instruction_parameters> Steps, int Depth) second, DistanceField node, float value, bool commutes)
        => (commutes && second.Depth > first.Depth ? (second, first) : (first, second)) switch {
            var (under, over) => ((under.Steps + over.Steps).Add(Operator(node, value)), int.Max(under.Depth, over.Depth + 1)),
        };

    private static (Seq<rasm_metal_field_instruction_parameters> Steps, int Depth) Postfix(DistanceField field, Matrix3x2 frame)
        => field.Switch(frame,
            empty: static (frame, empty) => Leaf(empty, frame, Vector4.Zero, Vector4.Zero),
            ellipse: static (frame, ellipse) => Leaf(ellipse, frame, new Vector4(ellipse.Half, ellipse.Exponent, 0f), Vector4.Zero),
            box: static (frame, box) => Leaf(box, frame, new Vector4(box.Half, box.Roundness, 0f), Vector4.Zero),
            polygon: static (frame, polygon) => Leaf(polygon, frame, new Vector4(polygon.Half, polygon.Sides, polygon.Inset), new Vector4(polygon.Roundness, 0f, 0f, 0f)),
            ring: static (frame, ring) => Leaf(ring, frame, new Vector4(ring.Half, ring.Exponent, ring.Inset), Vector4.Zero),
            cross: static (frame, cross) => Leaf(cross, frame, new Vector4(cross.Half, cross.Inset, cross.Roundness), Vector4.Zero),
            heart: static (frame, heart) => Leaf(heart, frame, new Vector4(heart.Half, 0f, 0f), Vector4.Zero),
            triangle: static (frame, triangle) => Leaf(triangle, frame, new Vector4(triangle.Half, triangle.Apex, triangle.Roundness), Vector4.Zero),
            capsule: static (frame, capsule) => Leaf(capsule, frame, new Vector4(capsule.Start, capsule.End.X, capsule.End.Y), new Vector4(capsule.From, capsule.To, 0f, 0f)),
            placed: static (frame, placed) =>
                Postfix(placed.Field, frame * Matrix3x2.CreateTranslation(-placed.Center) * Matrix3x2.CreateRotation(-(float)placed.Rotation.Radians)),
            inverted: static (frame, inverted) => Postfix(inverted.Field, frame) switch { var program => program with { Steps = program.Steps.Add(Operator(inverted, 0f)) } },
            union: static (frame, union) => Joined(Postfix(union.First, frame), Postfix(union.Second, frame), union, union.Smoothing, commutes: true),
            difference: static (frame, difference) => Joined(Postfix(difference.First, frame), Postfix(difference.Second, frame), difference, difference.Smoothing, commutes: false),
            intersection: static (frame, intersection) => Joined(Postfix(intersection.First, frame), Postfix(intersection.Second, frame), intersection, intersection.Smoothing, commutes: true),
            morph: static (frame, morph) => Joined(Postfix(morph.First, frame), Postfix(morph.Second, frame), morph, morph.Progress, commutes: false));

    private static (Seq<rasm_metal_field_instruction_parameters> Steps, int Depth) Leaf(DistanceField node, Matrix3x2 frame, Vector4 first, Vector4 second)
        => (Seq(new rasm_metal_field_instruction_parameters { code = node.Code, frame = frame, first = first, second = second }), 1);

    private static rasm_metal_field_instruction_parameters Operator(DistanceField node, float value)
        => new() { code = node.Code, frame = Matrix3x2.Identity, first = new Vector4(value, 0f, 0f, 0f) };

    // --- [CODES]

    internal static string Named(object value) => s_names(value.GetType());

    internal static string Named(object value, object variant) => s_variants((value.GetType(), variant.GetType()));
}
