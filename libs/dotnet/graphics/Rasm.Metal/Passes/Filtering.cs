using System.Drawing;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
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
    private const float SliceSpacing = 12f / 31f;

    private static readonly int s_slices = 2 * ((int)float.Ceiling((float.Log2((float)Half.MaxValue) - float.Log2(FrameStatistic.Floor)) / SliceSpacing / 2f) + 1);
    private static readonly ImageFilter.Correlation s_scharr = EdgeOperator.Scharr.Kernels[0];
    private static readonly Convolution s_structureWindow = Window(s_scharr);
    private static readonly float[] s_structure = [
        .. s_scharr.Weights.Select(static weight => weight * EdgeOperator.Scharr.Gain),
        .. Range(0, s_scharr.Weights.Length).Select(static at => s_scharr.Weights[at % s_scharr.Height * s_scharr.Width + at / s_scharr.Height] * EdgeOperator.Scharr.Gain),
    ];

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
            ImageFilter.AdaptiveSharpen sharpen => Pass(target =>
                IO.lift(Fault.Unless(
                    sharpen.Amount is >= 0f and < float.PositiveInfinity && sharpen.Radius is >= 0f and < float.PositiveInfinity
                    && sharpen.Onset >= 0f && sharpen.Ceiling >= sharpen.Onset && float.IsFinite(sharpen.Ceiling), ImagingReason.Range, sharpen))
                .Bind(_ => target.Dispatch(Parameters.Of(new Adaptive_sharpen_parameters {
                    luminance = sharpen.Working.Luminance, amount = sharpen.Amount, radius = sharpen.Radius, onset = sharpen.Onset, ceiling = sharpen.Ceiling,
                }).Called(KernelPrograms.Named(sharpen)) with { WorkUnits = 9L }, [target.Source]))),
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
                from restored in target.Scope.Dispatch(denoised ? "denoise_residual" : "apply_residual",
                    target.Destination, [target.Source, reference, estimate])
                select restored),
            ImageFilter.Ghosts ghosts => Pass(target => target.Scope.Image(ghosts.Wide).Bind(wide => target.Scope.Dispatch(
                new Ghost_copies { count = ghosts.Count, first = ghosts.First, last = ghosts.Last, modulation = ghosts.Modulation, shift = ghosts.Shift },
                target.Destination, [target.Source, wide], ghosts.Count))),
            ImageFilter.BokehGather gather => Pass(target => Defocus.Gather(target, gather)),
            ImageFilter.LocalTone tone => Pass(target =>
                (from _ in IO.lift(Fault.Unless(tone.Cell is > 0d and <= int.MaxValue && double.IsFinite(tone.Surround) && tone.BaseMix is >= 0f and <= 1f,
                    ImagingReason.Range, (tone.Cell, tone.Surround, tone.BaseMix)))
                 let pitch = (int)double.Ceiling(tone.Cell)
                 from grid in IO.lift(PixelExtent.Validated((target.Extent.Width - 1) / pitch + 1, (target.Extent.Height - 1) / pitch + 1))
                 from levels in target.Scratch
                 from stops in target.Scratch
                 from slabs in target.Scope.Scratch(grid, 2 * s_slices)
                 from rawCells in target.Scope.Scratch(grid)
                 from cells in target.Scope.Scratch(grid)
                 from logged in target.Scope.Dispatch(Statistics.Luminance(Statistics.Region(target.Extent), tone.Working) with {
                     logarithmic = true.Flag,
                     stored = true.Flag,
                     uncovered = float.PositiveInfinity,
                 }, levels, [target.Source])
                 from range in Statistics.Extrema(target.Scope, levels)
                 from placed in target.Scope.Dispatch(new Tone_stops { density = 1f / SliceSpacing, slices = s_slices }, stops, [target.Source, levels, range])
                 from splatted in target.Scope.Dispatch(
                     Parameters.Of(new Tone_splat { pitch = pitch, slices = s_slices }).Called("tone_splat") with {
                         GroupLimit = Some(new MTLSize(pitch, pitch, 1)),
                         WorkUnits = (long)pitch * pitch,
                     }, slabs, [stops], additionalDestinations: [rawCells])
                 from taps in IO.lift(Gaussian.Kernel(Spread(tone.Cell, pitch)))
                 let weights = taps.Select(static tap => (float)tap).ToArray()
                 from layered in weights.Length <= 1
                     ? IO.pure(unit)
                     : from scratch in target.Scope.Scratch(grid, 2 * s_slices)
                       from blurred in Seq((Read: slabs, Write: scratch, Vertical: false), (Read: scratch, Write: slabs, Vertical: true))
                           .MapM(sweep => target.Scope.Dispatch(
                               Parameters.Of(new Tone_blur { taps = (uint)weights.Length, vertical = sweep.Vertical.Flag }).Called("tone_blur") with {
                                   GroupLimit = Some(new MTLSize(s_slices / 2, 1, 1)),
                                   WorkUnits = (long)weights.Length * (s_slices / 2),
                               }, sweep.Write, [sweep.Read], inlineWeights: weights))
                       from released in IO.lift(scratch.Free)
                       select unit
                 let surround = Spread(tone.Surround, pitch)
                 from surrounded in Blur(new Target(target.Scope, rawCells, cells, grid), surround, surround, WrapMode.Black)
                 from graded in target.Dispatch(
                     Parameters.Of(new Local_tone_parameters {
                         highlights = tone.Highlights, shadows = tone.Shadows, detail = tone.Detail,
                         scale = 1f / pitch, pivot = float.Log2(Metering.MiddleGray), base_mix = tone.BaseMix,
                     }).Called(KernelPrograms.Named(tone)),
                     [target.Source, stops, slabs, cells])
                 select graded).Bracket()),
            ImageFilter.KuwaharaQuadrants quadrants => Pass(target =>
                from valid in IO.lift(Fault.Unless(
                    quadrants.Radius.Value >= 0f && (double)quadrants.Radius.Magnitude + int.Max(target.Extent.Width, target.Extent.Height) < int.MaxValue,
                    ImagingReason.Range, quadrants.Radius))
                let reach = (int)quadrants.Radius.Value
                let varied = quadrants.Radius.IsVarying
                let fractional = quadrants.Fractional && (varied || quadrants.Radius.Value != reach)
                let width = target.Extent.Width + reach
                let height = target.Extent.Height + reach
                from chosen in (varied, fractional, reach) switch {
                    (false, false, 0) => target.Dispatch(
                        Parameters.Of(new Kuwahara_quadrants_parameters { finish = Finish(quadrants.Finish) }).Called(quadrants, taps: 9L),
                        [target.Source, target.Source, target.Source]),
                    (false, false, _) when int.Max(width, height) <= TexturePool.MaximumExtent => SummedQuadrants(target, quadrants, reach, width, height),
                    _ => IntegralQuadrants(target, quadrants, varied, fractional),
                }
                select chosen),
            ImageFilter.KuwaharaSectors sectors => Pass(target => Sectors(target, sectors)),
            ImageFilter.EdgeResponse response => Pass(target => Respond(target, response.Operator)),
            ImageFilter.Canny canny => Pass(target => CoreImageRendering.Canny(target, canny)),
            ImageFilter.Lines lines => Pass(target => Contours.Line(target, lines), lights: lines.Underlay.IsSome ? [lines.Line] : [lines.Line, lines.Under]),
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

    private static double Spread(double sigma, int pitch) => double.Sqrt(double.Max(sigma * sigma - (double)pitch * pitch / 4d, 0d)) / pitch;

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
            across = kernel.Border.Code(), down = kernel.Border.Code(),
        };

    private static IO<Unit> Correlate(Target target, ImageFilter.Correlation kernel)
        => IO.lift(Fault.Unless(kernel.Width > 0 && kernel.Height > 0 && (long)kernel.Width * kernel.Height == kernel.Weights.Length,
                ImagingReason.Miscounted, (kernel.Width, kernel.Height, kernel.Weights.Length)))
            .Bind(_ => target.Scope.Dispatch(
                Parameters.Of(Window(kernel)).Called("convolution_tiled") with { WorkUnits = kernel.Weights.Length, Vertical = kernel is { Width: 1, Height: > 1 } },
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

    private static IO<Unit> IntegralQuadrants(Target target, ImageFilter.KuwaharaQuadrants quadrants, bool varied, bool fractional)
        => (from sums in target.Scope.Temporary(target.Extent, 1, 4)
            from squares in target.Scope.Temporary(target.Extent, 1, 4)
            from first in Integral(target with { Destination = sums }, squares: false)
            from second in Integral(target with { Destination = squares }, squares: true)
            let finish = Finish(quadrants.Finish)
            let prefixReads = 4L * 2L * 4L * 4L
            from chosen in target.Dispatch(
                Parameters.Of(bind => new Kuwahara_quadrants_varied_parameters {
                    reach = quadrants.Radius.Parameters(plane => bind(plane)), finish = finish,
                }).Called(fractional ? "kuwahara_quadrants_fractional" : "kuwahara_quadrants_varied",
                    prefixReads + (varied ? 4L : 0L) + (finish.hold > 0f ? 5L : 0L)), [sums, squares, target.Source])
            select chosen).Bracket();

    private static IO<Unit> SummedQuadrants(Target target, ImageFilter.KuwaharaQuadrants quadrants, int reach, int width, int height) {
        Seq<bool> axes = [true, false];
        return axes.FoldM((Means: target.Source, Squares: target.Source),
                (previous, across) => from extent in IO.lift(PixelExtent.Validated(width, across ? target.Extent.Height : height))
                                      from means in target.Scope.Temporary(extent, 1, 4)
                                      from squares in target.Scope.Temporary(extent, 1, 4)
                                      from encoded in target.Scope.Dispatch(Parameters.Of(new Box_moments_parameters {
                                          reach = reach, across = across ? 1 : 0, down = across ? 0 : 1, square_values = across.Flag,
                                      }).Called("box_moments") with { WorkUnits = reach + 1L }, means,
                                          [previous.Means, previous.Squares], additionalDestinations: [squares])
                                      select (Means: (MPSImage)means, Squares: (MPSImage)squares))
            .Bind(moments => target.Dispatch(
                Parameters.Of(new Kuwahara_quadrants_parameters { reach = reach, finish = Finish(quadrants.Finish) }).Called(KernelPrograms.Named(quadrants)),
                [moments.Means, moments.Squares, target.Source])).Bracket();
    }

    private static IO<Unit> Sectors(Target target, ImageFilter.KuwaharaSectors sectors) {
        int levels = sectors.Radius.Coverage.IsSome ? 0 : Decimation(sectors.Radius.Magnitude / 2d, target.Extent.ShortSide, WrapMode.Clamp);
        return (from reduced in Reduced(target, levels, levels)
                let ratio = (float)reduced.Extent.ShortSide / target.Extent.ShortSide
                let radius = sectors.Radius with { Value = sectors.Radius.Value * ratio }
                from tensor in target.Scope.Scratch(reduced.Extent)
                from structure in target.Scope.Scratch(reduced.Extent)
                from multiplied in target.Scope.Dispatch(
                    Parameters.Of(s_structureWindow).Called("convolution_tensor_tiled") with { WorkUnits = s_structure.Length },
                    tensor, [reduced.Image], inlineWeights: s_structure)
                let uniformity = sectors.Uniformity * ratio
                from smoothed in Blur(new Target(target.Scope, tensor, structure, reduced.Extent), uniformity, uniformity, WrapMode.Clamp)
                from side in IO.lift(Kuwahara.SectorWidth(radius, sectors.Eccentricity))
                from paint in target.Scope.Scratch(reduced.Extent)
                from filtered in target.Scope.Dispatch(
                    Parameters.Of(bind => new Kuwahara_sectors_parameters {
                        radius = radius.Parameters(plane => bind(plane)), sharpness = sectors.Sharpness, eccentricity = sectors.Eccentricity,
                    }).Called(KernelPrograms.Named(sectors)) with { WorkUnits = side * (side + 1L) / 2L }, paint, [reduced.Image, structure])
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
            weave = new Canvas_weave_parameters {
                rotation = (float)double.Ieee754Remainder((double)settings.Weave.Rotation.Radians, double.Tau),
                pitch_ratio = settings.Weave.PitchRatio, raised_yarn = settings.Weave.RaisedYarn, recessed_yarn = settings.Weave.RecessedYarn,
                slub = settings.Weave.Slub, tooth = settings.Weave.Tooth, seed = settings.Weave.Seed,
            },
        }).IfNone(default(Kuwahara_finish_parameters));

    // --- [EDGES]

    private static IO<Unit> Respond(Target target, EdgeOperator edge)
        => from first in IO.lift(edge.Kernels.Head.ToFin(Fault.Of(ImagingReason.NoSamples, edge.Key)))
           let weights = edge.Kernels.SelectMany(static kernel => kernel.Weights).ToArray()
           from responded in target.Scope.Dispatch(
               Parameters.Of(new Convolution_edges {
                   window = Window(first), count = (uint)edge.Kernels.Count, response = new Edge_response_parameters { strongest = edge.Strongest.Flag, gain = edge.Gain },
               }).Called("convolution_edges_tiled") with { WorkUnits = weights.Length }, target.Destination, [target.Source], inlineWeights: weights)
           select responded;

    private static IO<Unit> Guide(Target target, ImageFilter.Guided guided) {
        PixelExtent extent = target.Extent;
        int scale = (extent.ShortSide, guided.Diameter) switch { ( >= 512, >= 9) => 4, ( >= 256, >= 5) => 2, _ => 1 };
        return (from guide in target.Read(guided.Guide)
                from weights in guided.Weights.Traverse(target.Read).As()
                from shaped in IO.lift(Fault.Unless(
                    int.IsOddInteger(guided.Diameter) && guided.Diameter > 0 && float.IsFinite(guided.Epsilon) && guided.Epsilon >= 0f && guide.FeatureChannels >= 3,
                    ImagingReason.Range, (guided.Diameter, guided.Epsilon, guide.FeatureChannels)))
                from grid in IO.lift(PixelExtent.Validated((extent.Width + scale - 1) / scale, (extent.Height + scale - 1) / scale))
                from source in Plane(target.Source, grid)
                from weight in weights.Traverse(image => Plane(image, grid)).As()
                from guidance in Resampling.Bilinear(target.Scope, guide, grid)
                from coefficients in target.Scope.Scratch(grid)
                from filter in use(() => new MPSImageGuidedFilter(target.Scope.Encoder.Device, (nuint)(guided.Diameter / scale | 1)) { Epsilon = guided.Epsilon })
                from regressed in IO.lift(() => filter.EncodeRegression(
                    target.Scope.Stream.Settled().RootCommandBuffer, source.Texture, guidance.Texture, weight.Match<IMTLTexture?>(Some: static held => held.Texture, None: static () => null), coefficients.Texture))
                from full in Resampling.Bilinear(target.Scope, coefficients, extent)
                from reconstructed in target.Scope.Scratch(extent, 1)
                from encoded in IO.lift(() => filter.EncodeReconstruction(target.Scope.Stream.Settled().RootCommandBuffer, guide.Texture, full.Texture, reconstructed.Texture))
                from spread in target.Scope.Dispatch("image_first_channel", target.Destination, [reconstructed])
                select spread).Bracket();

        IO<MPSImage> Plane(MPSImage image, PixelExtent grid)
            => from plane in target.Scope.Scratch(target.Extent, 1)
               from copied in target.Scope.Dispatch("image_first_channel", plane, [image])
               from scaled in Resampling.Bilinear(target.Scope, plane, grid)
               select scaled;
    }
}
