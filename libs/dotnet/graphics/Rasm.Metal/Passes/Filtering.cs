using System.Drawing;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Target(CommandScope Scope, MPSImage Source, MPSImage Destination, PixelExtent Extent) {
    internal IO<MPSTemporaryImage> Scratch => Scope.Scratch(Extent);

    internal IO<Unit> Dispatch(KernelDispatch dispatch, Seq<MPSImage> inputs) => Scope.Dispatch(dispatch, Destination, inputs);

    internal IO<MPSImage> Read(PixelPass pass)
        => from image in Scope.Image(pass)
           from matched in IO.lift(Fault.Unless((image.Width, image.Height) == ((nuint)Extent.Width, (nuint)Extent.Height),
               MetalReason.Mismatch, (image.Width, image.Height, Extent)))
           select image;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Filtering {
    // --- [PLANNING]

    internal static Work Plan(PixelPass.Filtered pass) {
        (Func<Target, IO<Unit>> encode, Func<PixelExtent, Fin<PixelExtent>> extent, Seq<PixelPass> lights) = Program(pass.Filter);
        return Work.Transform(pass.Input, (pass.Filter, lights), (scope, _, source, destination) => Apply(scope, source, destination, encode),
            (_, source) => extent(source));
    }

    internal static IO<Unit> Encode(CommandScope scope, ImageFilter filter, MPSImage source, MPSImage destination)
        => Apply(scope, source, destination, Program(filter).Encode);

    private static IO<Unit> Apply(CommandScope scope, MPSImage source, MPSImage destination, Func<Target, IO<Unit>> encode)
        => source.Colored.Bind(extent => encode(new Target(scope, source, destination, extent)));

    private static (Func<Target, IO<Unit>> Encode, Func<PixelExtent, Fin<PixelExtent>> Extent, Seq<PixelPass> Lights) Program(ImageFilter filter)
        => filter switch {
            ImageFilter.Gaussian gaussian => Pass(target => Blur(target, gaussian.SigmaX, gaussian.SigmaY, gaussian.Border)),
            ImageFilter.Separable separable => Pass(target => Separate(target, separable)),
            ImageFilter.Correlation correlation => Pass(target => Correlate(target, correlation)),
            ImageFilter.Box box => Pass(target => IO.lift(PixelExtent.Validated(box.Width, box.Height)).Bind(window =>
                int.IsOddInteger(window.Width) && int.IsOddInteger(window.Height)
                    ? target.Scope.Encode(MPSImageEdgeMode.Clamp, window, static (device, size) => new MPSImageBox(device, (nuint)size.Width, (nuint)size.Height),
                        target.Source, target.Destination, window)
                    : Separate(target, new ImageFilter.Separable([.. Enumerable.Repeat(1d / window.Width, window.Width)],
                        [.. Enumerable.Repeat(1d / window.Height, window.Height)], WrapMode.Clamp)))),
            ImageFilter.Integral integral => Pass(target => Integral(target, integral.Squares)),
            ImageFilter.Laplacian => Pass(static target => target.Scope.Encode(MPSImageEdgeMode.Clamp, static device => new MPSImageLaplacian(device), target.Source, target.Destination)),
            ImageFilter.Slopes slopes => Pass(target =>
                IO.lift(Fault.Unless(slopes.Reach > 0f && float.IsNormal(slopes.Reach), ImagingReason.Range, slopes))
                .Bind(_ => target.Scope.Dispatch(new Relief_slopes { reach = slopes.Reach }, target.Destination, [target.Source], workUnits: 8L))),
            ImageFilter.AdaptiveSharpen sharpen => Pass(target =>
                IO.lift(Fault.Unless(
                    sharpen.Amount is >= 0f and < float.PositiveInfinity && sharpen.Radius is >= 0f and < float.PositiveInfinity
                    && sharpen.Onset >= 0f && sharpen.Ceiling >= sharpen.Onset && float.IsFinite(sharpen.Ceiling), ImagingReason.Range, sharpen))
                .Bind(_ => target.Dispatch(Parameters.Of(sharpen.Parameters(new Light_weights { rgb = sharpen.Working.Luminance })).Called("imaging_sharpen", 9L), [target.Source]))),
            ImageFilter.Dilate dilate => Pass(target =>
                (from probe in IO.lift(Odd(dilate))
                 from kernel in use(() => new MPSImageDilate(target.Scope.Encoder.Device, (nuint)probe.Width, (nuint)probe.Height, probe.Values))
                 from dilated in target.Scope.Encode(kernel, target.Source, target.Destination, (long)probe.Width * probe.Height)
                 select dilated).Bracket()),
            ImageFilter.Crop { Region: var region } => Pass(target => target.Scope.Copy(target.Destination, [(target.Source, region, Point.Empty)]),
                source => from extent in PixelExtent.Validated(region.Width, region.Height)
                          from fit in Fault.Unless(region.Left >= 0 && region.Top >= 0 && region.Left <= source.Width - region.Width
                              && region.Top <= source.Height - region.Height, ImagingReason.Range, (region, source))
                          select extent),
            ImageFilter.Scale scale => Pass(target => Resample(target, scale), _ => scale.Extent),
            ImageFilter.Transpose => Pass(static target => target.Scope.Encode(MPSImageEdgeMode.Zero, static device => new MPSImageTranspose(device), target.Source, target.Destination),
                static source => source.Transposed),
            ImageFilter.CumulativeSum sum => Pass(target => Sorting.Accumulate(target.Scope, sum, target.Extent, target.Source, target.Destination)),
            ImageFilter.RowMinimum => Pass(static target => target.Scope.Encode(MPSImageEdgeMode.Zero, static device => new MPSImageReduceRowMin(device), target.Source, target.Destination),
                static source => PixelExtent.Validated(2, source.Height)),
            ImageFilter.Film film => Pass(target => Films.Photographed(target, film)),
            ImageFilter.FilmDamage damage => Pass(target => Films.Worn(target, damage)),
            ImageFilter.FilmGate gate => Pass(target => Films.Gated(target, gate)),
            ImageFilter.LightLeak leak => Pass(target => Films.Fogged(target, leak)),
            ImageFilter.NormalScores scores => Pass(target => Sorting.Score(target.Scope, scores, target.Extent, target.Source, target.Destination)),
            ImageFilter.Bloom bloom => Pass(target => {
                return IO.lift(Fault.Unless(
                    bloom.Levels >= 0 && bloom.Core is >= 0f and < float.PositiveInfinity && bloom.Falloff is >= 0f and < float.PositiveInfinity
                        && bloom.OutermostWeight is >= 0f and <= 1f && bloom.OutlierSuppressionLevels >= 0
                        && float.IsFinite(bloom.Tint.X) && float.IsFinite(bloom.Tint.Y) && float.IsFinite(bloom.Tint.Z), ImagingReason.Range, bloom)).Bind(Encode);

                IO<Unit> Encode(Unit _) {
                    int limit = 32 - int.LeadingZeroCount(int.Max(target.Extent.Width, target.Extent.Height) - 1);
                    int count = int.Min(limit, bloom.Levels);
                    float decay = float.Exp2(-bloom.Falloff);
                    return count is 0
                        ? target.Scope.Copy(target.Source, target.Destination, target.Extent)
                        : (from pyramid in Resampling.Pyramid(target.Extent, target.Source, count, count, Downsample)
                           from merged in toSeq(Range(0, count)).Rev().FoldM((pyramid[^1].Image, 0f),
                               (coarse, level) => Merge(pyramid[level], coarse, level))
                           select unit).Bracket();

                    IO<(MPSImage Image, float Halo)> Merge((PixelExtent Extent, MPSImage Image) fine, (MPSImage Image, float Halo) coarse, int level)
                        => from output in level is 0 ? IO.pure(target.Destination) : target.Scope.Scratch(fine.Extent).Map<MPSImage>(static image => image)
                           let halo = decay * ((level == count - 1 ? bloom.OutermostWeight : 1f) + coarse.Halo)
                           from encoded in target.Scope.Dispatch(new Bloom_merge {
                               weight = halo is 0f ? 0f : halo / (halo + (level is 0 ? bloom.Core : 1f)), tint = level is 0 ? bloom.Tint : Vector3.One,
                           }, output, [fine.Image, coarse.Image])
                           select (output, halo);
                }

                IO<MPSImage> Downsample(MPSImage image, PixelExtent size, int level)
                    => from coarse in target.Scope.Scratch(size)
                       from encoded in target.Scope.Dispatch(new Bloom_downsample { weighted = (level < bloom.OutlierSuppressionLevels).Flag }, coarse, [image])
                       select (MPSImage)coarse;
            }),
            ImageFilter.Residual residual => Pass(target =>
                from reference in target.Scope.Image(residual.Reference)
                from estimate in target.Scope.Image(residual.Estimate)
                from before in reference.Colored
                from after in estimate.Colored
                let denoised = residual.Estimate is PixelPass.Denoised
                from fitted in IO.lift(Fault.Unless(!denoised || before == after, MetalReason.Mismatch, (before, after)))
                from restored in target.Scope.Dispatch(
                    Parameters.NoArguments.Called("imaging_residual_restored") with { Constants = [((int)InternalMetalTypes.residual_constant_denoised, denoised.Flag)] },
                    target.Destination, [target.Source, reference, estimate])
                select restored),
            ImageFilter.Ghosts ghosts => Pass(target => target.Scope.Image(ghosts.Wide).Bind(wide => target.Scope.Dispatch(ghosts.Parameters(), target.Destination, [target.Source, wide], ghosts.Count))),
            ImageFilter.BokehGather gather => Pass(target => Defocus.Gather(target, gather)),
            ImageFilter.LocalTone tone => Pass(target => LocalContrast.Toned(target, tone)),
            ImageFilter.Extremum extremum => Pass(target => Restoration.Extreme(target, extremum)),
            ImageFilter.NoiseReduction noise => Pass(target => Restoration.Quieted(target, noise)),
            ImageFilter.DefectRepair defects => Pass(target => Restoration.Repaired(target, defects)),
            ImageFilter.Repair repair => Pass(target => target.Read(repair.Holes).Bind(holes => Restoration.Filled(target, repair.Filling, holes))),
            ImageFilter.FringeRemoval fringes => Pass(target => Restoration.Defringed(target, fringes)),
            ImageFilter.FlickerRemoval flicker => Pass(target => Restoration.Steadied(target, flicker)),
            ImageFilter.Foreground foreground => Pass(target => Restoration.Parted(target, foreground)),
            ImageFilter.KuwaharaSectors sectors => Pass(target => Sectors(target, sectors)),
            ImageFilter.EdgeResponse response => Pass(target => Respond(target, response.Operator)),
            ImageFilter.Canny canny => Pass(target => CoreImageRendering.Canny(target, canny)),
            ImageFilter.Lines lines => Pass(target => Contours.Line(target, lines), lights: lines.Underlay.IsSome ? [lines.Line] : [lines.Line, lines.Under]),
            ImageFilter.CoherentLines lines => Pass(target => Inked(target, lines)),
            ImageFilter.EdgeMatte { Matte: var matte } edge => Pass(target =>
                IO.lift(Fault.Unless(edge.Reach is >= 0f and < float.PositiveInfinity, ImagingReason.Range, edge.Reach))
                .Bind(_ => target.Dispatch(Parameters.Of(new Edge_matte {
                    matte = new Threshold_matte {
                        foreground = matte.Foreground, background = matte.Background, threshold = matte.Threshold, softness = matte.Softness, luminance = matte.Working.Luminance,
                    },
                    reach = edge.Reach,
                }).Called("imaging_edge_matte", 9L), [target.Source]))),
            ImageFilter.Hatched hatched => Pass(target => Painting.Hatch(target, hatched)),
            ImageFilter.Stippled stippled => Pass(target => Painting.Stipple(target, stippled)),
            ImageFilter.Watercolor wash => Pass(target => Painting.Wash(target, wash)),
            ImageFilter.Outlines outlines => Pass(target => Contours.Outline(target, outlines), lights: outlines.Strokes.Map(static stroke => stroke.Color).Add(outlines.Paper)),
            ImageFilter.Guided guided => Pass(target => Guide(target, guided)),
        };

    private static (Func<Target, IO<Unit>> Encode, Func<PixelExtent, Fin<PixelExtent>> Extent, Seq<PixelPass> Lights) Pass(
        Func<Target, IO<Unit>> encode, Func<PixelExtent, Fin<PixelExtent>>? extent = null, Seq<SignalLight> lights = default)
        => (encode, extent ?? Fin.Succ, lights.Map(ColorKernels.Lit));

    // --- [CONVOLUTION]

    private static IO<Unit> Integral(Target target, bool squares)
        => squares
            ? target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageIntegralOfSquares(d), target.Source, target.Destination)
            : target.Scope.Encode(MPSImageEdgeMode.Zero, static d => new MPSImageIntegral(d), target.Source, target.Destination);

    internal static IO<Unit> Blur(Target target, double sigmaX, double sigmaY, WrapMode border) {
        int levelX = Decimation(sigmaX, target.Extent.Width, border);
        int levelY = Decimation(sigmaY, target.Extent.Height, border);
        bool coarse = levelX > 0 || levelY > 0;
        return sigmaX == sigmaY && sigmaX is >= 0.5d and <= 4d && border == WrapMode.Clamp
            ? target.Scope.Encode(MPSImageEdgeMode.Clamp, (float)sigmaX, static (device, sigma) => new MPSImageGaussianBlur(device, sigma),
                target.Source, target.Destination)
            : (from support in IO.lift(Gaussian.Taps(4d * sigmaX).Bind(_ => Gaussian.Taps(4d * sigmaY)))
               from reduced in Reduced(target, levelX, levelY)
               let coarseX = CoarseSigma(sigmaX, target.Extent.Width, reduced.Extent.Width, levelX)
               let coarseY = CoarseSigma(sigmaY, target.Extent.Height, reduced.Extent.Height, levelY)
               from row in IO.lift(Gaussian.Kernel(coarseX))
               from column in coarseY == coarseX ? IO.pure(row) : IO.lift(Gaussian.Kernel(coarseY))
               from blurred in coarse ? target.Scope.Scratch(reduced.Extent, (int)target.Source.FeatureChannels).Map<MPSImage>(static image => image)
                   : IO.pure(target.Destination)
               from filtered in Separate(new Target(target.Scope, reduced.Image, blurred, reduced.Extent), new ImageFilter.Separable(row, column, border))
               from upsampled in coarse ? target.Scope.Dispatch("cubic_upsample", target.Destination, [blurred]) : IO.pure(unit)
               select upsampled).Bracket();
    }

    private static IO<(PixelExtent Extent, MPSImage Image)> Reduced(Target target, int levelX, int levelY)
        => Resampling.Pyramid(target.Extent, target.Source, levelX, levelY, (image, next, step) =>
            from coarse in Resampling.Bilinear(target.Scope, image, next)
            from freed in IO.lift(() => step > 0 && image is MPSTemporaryImage owned ? owned.Free() : unit)
            select coarse).Map(static levels => levels[^1]);

    private static int Decimation(double sigma, int extent, WrapMode border)
        => border == WrapMode.Clamp && sigma > 4d
            ? int.Min(int.Max(1, (int)double.Floor(double.Log2(sigma / 3d))), int.Max(0, double.ILogB(extent) - 5))
            : 0;

    private static double CoarseSigma(double sigma, int full, int coarse, int levels) {
        double scale = (double)full / coarse;
        return levels is 0 ? sigma : double.Sqrt(double.Max(sigma * sigma - (5d * scale * scale - 1d) / 12d, 0d)) / scale;
    }

    private static IO<Unit> Separate(Target target, ImageFilter.Separable separable)
        => Seq((Width: separable.Row.Length, Height: 1, Taps: separable.Row), (Width: 1, Height: separable.Column.Length, Taps: separable.Column))
            .Filter(static pass => pass.Taps is not [1d])
            .Map(pass => new ImageFilter.Correlation(pass.Width, pass.Height, [.. pass.Taps.Select(static tap => (float)tap)], separable.Border)) switch {
                [] => target.Scope.Copy(target.Source, target.Destination, target.Extent),
                [var only] => Correlate(target, only),
                [var across, var down, ..] => (
                    from row in target.Scope.Scratch(target.Extent, (int)target.Source.FeatureChannels)
                    from swept in Correlate(target with { Destination = row }, across)
                    from correlated in Correlate(target with { Source = row }, down)
                    select correlated).Bracket(),
            };

    private static Convolution Window(ImageFilter.Correlation kernel)
        => new() {
            width = (uint)kernel.Width, height = (uint)kernel.Height, origin_x = -(kernel.Width / 2), origin_y = -(kernel.Height / 2),
            across = kernel.Border.Code, down = kernel.Border.Code,
        };

    private static IO<Unit> Correlate(Target target, ImageFilter.Correlation kernel)
        => IO.lift(Fault.Unless(kernel.Width > 0 && kernel.Height > 0 && (long)kernel.Width * kernel.Height == kernel.Weights.Length,
                ImagingReason.Miscounted, (kernel.Width, kernel.Height, kernel.Weights.Length)))
            .Bind(_ => target.Scope.Dispatch(
                Parameters.Of(Window(kernel)).Called("imaging_correlation") with { WorkUnits = kernel.Weights.Length, Vertical = kernel is { Width: 1, Height: > 1 } },
                target.Destination, [target.Source], inlineWeights: kernel.Weights.AsMemory()));

    private static Fin<(int Width, int Height, float[] Values)> Odd(ImageFilter.Dilate dilation)
        => from counted in Fault.Unless(
               dilation.Width > 0 && dilation.Height > 0 && (long)dilation.Width * dilation.Height == dilation.Probe.Length,
               ImagingReason.Miscounted, (dilation.Width, dilation.Height, dilation.Probe.Length))
           let width = dilation.Width | 1
           let height = dilation.Height | 1
           select (width, height, Range(0, checked(width * height))
               .Select(at => at / width < dilation.Height && at % width < dilation.Width ? dilation.Probe[at / width * dilation.Width + at % width] : float.MaxValue).ToArray());

    // --- [RESAMPLING]

    private static IO<Unit> Resample(Target target, ImageFilter.Scale scale)
        => scale.Sampling.Switch((Target: target, scale.Extent),
            nearest: static state => Warp(state.Target, state.Extent, Sampling.Nearest),
            linear: static state => Resampling.Bilinear(state.Target.Scope, state.Target.Source, state.Target.Destination),
            cubic: static state => Warp(state.Target, state.Extent, Sampling.Cubic),
            lanczos: static state => state.Extent.Width < state.Target.Extent.Width || state.Extent.Height < state.Target.Extent.Height
                ? state.Target.Scope.Encode(MPSImageEdgeMode.Clamp, static d => new MPSImageLanczosScale(d), state.Target.Source, state.Target.Destination)
                : Warp(state.Target, state.Extent, Sampling.Lanczos));

    private static IO<Unit> Warp(Target target, PixelExtent extent, Sampling sampling)
        => IO.lift(WarpMaps.Encode(new PixelPass.Warped(
                new PixelPass.Frame(),
                [new WarpSample(
                    new CoordinateMap.Planar(
                        Matrix3x2.CreateScale(target.Extent.Point(Vector2.One) / extent.Point(Vector2.One)), sampling, (WrapMode.Clamp, WrapMode.Clamp)),
                    Vector4.One)])))
            .Bind(dispatch => target.Dispatch(dispatch, [target.Source]));

    // --- [KUWAHARA]

    private static IO<Unit> Sectors(Target target, ImageFilter.KuwaharaSectors sectors) {
        int levels = sectors.Radius.Coverage.IsSome ? 0 : Decimation(sectors.Radius.Magnitude / 2d, target.Extent.ShortSide, WrapMode.Clamp);
        return (from reduced in Reduced(target, levels, levels)
                let ratio = (float)reduced.Extent.ShortSide / target.Extent.ShortSide
                let radius = sectors.Radius with { Value = sectors.Radius.Value * ratio }
                from tensor in target.Scope.Scratch(reduced.Extent)
                from structure in target.Scope.Scratch(reduced.Extent)
                from multiplied in target.Scope.Dispatch("imaging_structure_tensor", tensor, [reduced.Image], 9L)
                let uniformity = sectors.Uniformity * ratio
                from smoothed in Blur(new Target(target.Scope, tensor, structure, reduced.Extent), uniformity, uniformity, WrapMode.Clamp)
                from side in IO.lift(Kuwahara.SectorWidth(radius, sectors.Eccentricity))
                from paint in target.Scope.Scratch(reduced.Extent)
                from filtered in target.Scope.Dispatch(
                    Parameters.Of(bind => new Kuwahara_sectors_parameters {
                        radius = radius.Parameters(plane => bind(plane)), sharpness = sectors.Sharpness, eccentricity = sectors.Eccentricity,
                    }).Called(sectors, taps: side * (side + 1L) / 2L), paint, [reduced.Image, structure])
                from resolved in target.Dispatch(
                    Parameters.Of(new Brush_resolve_parameters {
                        finish = Finish(sectors.Finish), impasto = sectors.Impasto,
                        length = 2f * (float)sectors.Radius.Magnitude, bristle = float.Max(1f, (float)sectors.Radius.Magnitude / 4f),
                    }).Called("brush_resolve") with { WorkUnits = 19L },
                    [target.Source, paint, structure])
                select resolved).Bracket();
    }

    private static Kuwahara_finish_parameters Finish(Option<KuwaharaFinish> finish)
        => finish.Map(static settings => new Kuwahara_finish_parameters {
            hold = settings.Hold, low = settings.Band.Low, high = settings.Band.High, relief = settings.Relief, pitch = settings.Pitch,
            weave = settings.Weave.Parameters() with { rotation = (float)double.Ieee754Remainder(settings.Weave.Rotation.Radians, double.Tau) },
        }).IfNone(default(Kuwahara_finish_parameters));

    // --- [EDGES]

    private static IO<Unit> Respond(Target target, EdgeOperator edge)
        => from first in IO.lift(edge.Kernels.Head.ToFin(Fault.Of(ImagingReason.NoSamples, edge.Key)))
           let weights = edge.Kernels.SelectMany(static kernel => kernel.Weights).ToArray()
           from bounded in IO.lift(Fault.Unless(weights.Length <= (int)InternalMetalTypes.convolution_tap_limit, ImagingReason.Range, (edge.Key, weights.Length)))
           from responded in target.Scope.Dispatch(
               Parameters.Of(new imaging_edge_filters {
                   window = Window(first), count = (uint)edge.Kernels.Count, strongest = edge.Strongest.Flag, gain = edge.Gain,
               }).Called("imaging_edge_response") with { WorkUnits = weights.Length }, target.Destination, [target.Source], inlineWeights: weights)
           select responded;

    internal static IO<MPSImage> Structure(Target target, double smoothing, Seq<(Structure_source Kind, PixelPass Picture)> guides = default) {
        const float Faint = 0.01f;
        (int width, int height) = (target.Extent.Width, target.Extent.Height);
        int levels = 32 - BitOperations.LeadingZeroCount((uint)(int.Max(width, height) - 1));
        return from pictures in guides.MapM(guide => target.Scope.Image(guide.Picture).Map(picture => (guide.Kind, Picture: picture))).As()
               from structure in (pictures.IsEmpty ? Seq((Kind: Structure_source.picture, Picture: target.Source)) : pictures).Rev()
                   .FoldM(Option<MPSImage>.None, (under, guide) => Followed(under, guide)).As()
               select structure.IfNone(target.Source);

        IO<Option<MPSImage>> Followed(Option<MPSImage> under, (Structure_source Kind, MPSImage Picture) guide)
            => from tensor in target.Scratch
               from measured in target.Scope.DispatchSlots(
                   Parameters.NoArguments.Called("imaging_structure_tensor", 9L) with { Constants = [((int)MediaTypes.structure_constant_source, (uint)guide.Kind)] }, tensor, [Some(guide.Picture)])
               from gathered in toSeq(Range(1, levels)).FoldM(Seq((MPSImage)tensor), (held, level) => Leveled("imaging_structure_gather", level, [Some(held[level - 1])]).Map(held.Add)).As()
               from spread in toSeq(Range(0, levels + 1)).Rev().FoldM(Option<MPSImage>.None, (above, level) =>
                   Leveled("imaging_structure_spread", level, [Some(gathered[level]), above, None, level == 0 ? under : None]).Map(Some)).As()
               select spread;

        IO<MPSImage> Leveled(string entry, int level, Seq<Option<MPSImage>> read)
            => from size in IO.lift(PixelExtent.Validated((width + (1 << level) - 1) >> level, (height + (1 << level) - 1) >> level))
               from image in target.Scope.Scratch(size)
               from written in target.Scope.DispatchSlots(Parameters.Of(new Imaging_structure_level {
                   structure = new Imaging_structure { deviation = (float)smoothing, faint = Faint }, level = (uint)level, width = (uint)width, height = (uint)height,
               }).Called(entry, 5L), image, read)
               select (MPSImage)image;
    }

    private static IO<Unit> Inked(Target target, ImageFilter.CoherentLines lines) {
        Coherent_lines settings = new() {
            ink = lines.Ink, paper = lines.Paper, light = new Light_weights { rgb = lines.Working.Luminance }, width = lines.Width, threshold = lines.Threshold, softness = lines.Softness, coherence = lines.Coherence, fill = lines.Fill,
        };
        return (from valid in IO.lift(Fault.Unless(
                    lines.Width is > 0f and < float.PositiveInfinity && float.IsFinite(lines.Threshold) && lines.Softness is >= 0f and < float.PositiveInfinity
                        && lines.Coherence is >= 0f and < float.PositiveInfinity && lines.Fill is >= 0f and <= 65504f, ImagingReason.Range, lines))
                from response in target.Scratch
                from structure in Structure(target, lines.Smoothing)
                from measured in target.Scope.Dispatch(
                    Parameters.Of(settings).Called("imaging_line_response", 2L * (long)float.Min(InternalMetalTypes.line_profile_taps, 3f * lines.Width + 6f)), response, [target.Source, structure])
                from inked in target.Dispatch(Parameters.Of(settings).Called("imaging_coherent_lines", 2L + 2L * (long)float.Min(InternalMetalTypes.line_trace_taps, float.Ceiling(lines.Width * lines.Coherence))), [target.Source, response])
                select inked).Bracket();
    }

    private static IO<Unit> Guide(Target target, ImageFilter.Guided guided) {
        bool colored = guided.Color > 0f;
        int reduction = guided.Downsample.IfNone(guided.Radius switch { >= 16 => 4, >= 8 => 2, _ => 1 });
        (int moments, int lines) = (guided.Scalar, colored) switch { (true, true) => (4, 1), (true, false) => (2, 1), (false, true) => (7, 4), (false, false) => (3, 2) };
        Parameters record = Parameters.Of(new Imaging_guided {
            guide = new Guide_measure { light = new Light_weights { rgb = guided.Working.Luminance }, color = guided.Color, black = guided.Black },
            tolerance = guided.Tolerance * guided.Tolerance, radius = (uint)((guided.Radius - 1) / int.Max(reduction, 1) + 1),
        });
        return (from valid in IO.lift(Fault.Unless(
                    guided.Radius > 0 && reduction > 0 && guided.Tolerance is > 0f and < float.PositiveInfinity && guided.Tolerance * guided.Tolerance > 0f
                        && guided.Color is >= 0f and < float.PositiveInfinity && guided.Black is >= 0f and < float.PositiveInfinity, ImagingReason.Range, guided))
                from guide in target.Scope.Image(guided.Guide)
                from weights in guided.Weights.Traverse(target.Read).As()
                from grid in IO.lift(PixelExtent.Validated((target.Extent.Width - 1) / reduction + 1, (target.Extent.Height - 1) / reduction + 1))
                from guidance in IO.lift(guide.Dimensions)
                let texels = 2L * long.Max(Resampling.FootprintReads(target.Extent, grid), Resampling.FootprintReads(guidance, grid))
                from held in target.Scope.Scratch(grid, 4 * moments)
                from prepared in target.Scope.DispatchSlots(Kernel("imaging_guided_moments", texels) with { WritesLayers = true }, held, [Some(target.Source), Some(guide), weights])
                from across in Averaged(grid, held, moments, moments, down: false)
                from fitted in Averaged(grid, across, moments, lines, down: true, fits: true)
                from smoothed in Averaged(grid, fitted, lines, lines, down: false)
                from finished in Averaged(grid, smoothed, lines, lines, down: true)
                from restored in target.Dispatch(Kernel("imaging_guided", 1L + lines), [guide, finished])
                select restored).Bracket();

        IO<MPSTemporaryImage> Averaged(PixelExtent grid, MPSTemporaryImage prior, int read, int written, bool down, bool fits = false)
            => target.Scope.Chain(grid, prior, (input, output) => target.Scope.Dispatch(
                Kernel("imaging_guided_average", read * (long.Min(down ? grid.Height : grid.Width, 2L * guided.Radius / reduction + 1L) / 2L + 2L), down, fits) with { WritesLayers = true, Vertical = down },
                output, [input]), channels: 4 * written);

        KernelDispatch Kernel(string entry, long taps, bool down = false, bool fits = false)
            => record.Called(entry, taps) with {
                Constants = [
                    ((int)imaging_guided_constant.scalar, guided.Scalar.Flag), ((int)imaging_guided_constant.colored, colored.Flag),
                    ((int)imaging_guided_constant.column, down.Flag), ((int)imaging_guided_constant.fitted, fits.Flag),
                ],
            };
    }
}
