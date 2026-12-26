using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LocalContrast {
    private static readonly PixelExtent s_air = PixelExtent.Validated(32, 32).ThrowIfFail();

    // --- [LOCAL_TONE]

    internal static IO<Unit> Toned(Target target, ImageFilter.LocalTone filter) {
        int references = int.Max(2, (int)float.Ceiling((filter.Range.High - filter.Range.Low) / filter.Edge) + 1);
        int pairs = (references + 1) / 2;
        int levels = int.Max(2, int.Min(BitOperations.Log2((uint)target.Extent.ShortSide) - 1, int.Max(filter.Gains.Count - 1, 2 + BitOperations.Log2((uint)target.Extent.ShortSide) / 2)));
        int veil = filter.Haze.Map(haze => int.Clamp((int)double.Round(double.Log2(target.Extent.ShortSide * haze.VeilShare), MidpointRounding.ToEven), 1, levels)).IfNone(1);
        bool measured = filter.Haze.Exists(static haze => haze.Veil.IsNone);
        bool shaped = filter.Contrast != Vector2.One || filter.Lift != Vector2.Zero || filter.Gains.Exists(static gain => gain is not 0f);
        Local_tone record = new() {
            luminance = filter.Working.Luminance, pivot = float.Log2(Metering.MiddleGray), contrast = filter.Contrast, lift = filter.Lift, reach = filter.Reach,
            detail = filter.Detail, edge = filter.Edge, noise = filter.Noise, first_reference = filter.Range.Low, reference_spacing = filter.Edge,
            references = (uint)references, measured_air = filter.Haze.Exists(static haze => haze.Air.IsNone).Flag, veil_level = (uint)veil,
            veil_power = filter.Haze.Map(static haze => haze.VeilPower).IfNone(1f),
            haze = filter.Haze.Map(static haze => haze.Parameters(haze.Air.IfNone(Vector3.One))).IfNone(default(Haze)),
        };

        return (from valid in IO.lift(Fault.Unless(
                    target.Extent.ShortSide >= 8 && filter.Edge is > 0f and < float.PositiveInfinity && filter.Range.High > filter.Range.Low && references <= 64
                        && filter.Reach is > 0f and < float.PositiveInfinity && filter.Noise is >= 0f and < float.PositiveInfinity
                        && filter.Gains.ForAll(float.IsFinite) && Vector4.AllWhereAllBitsSet(Vector4.IsFinite(new Vector4(filter.Contrast, filter.Lift.X, filter.Lift.Y)))
                        && filter.Haze.ForAll(static haze => float.IsFinite(haze.Strength) && haze.MinimumTransmission is > 0f and <= 1f && haze.VeilPower is >= 1f and <= 64f),
                    ImagingReason.Range, filter))
                from air in filter.Haze.Filter(static haze => haze.Air.IsNone).Match(
                    Some: haze => from measured in target.Scope.Scratch(s_air)
                                  from encoded in target.Scope.Dispatch(
                                      KernelPrograms.Kernel(haze.Estimate(), 64L) with {
                                          Collective = Some(new ThreadgroupShape(new MTLSize(s_air.Width, s_air.Height, 1))),
                                          Block = (s_air.Width, s_air.Height),
                                      }, measured, [target.Source])
                                  select (MPSImage)measured,
                    None: () => IO.pure(target.Source))
                from given in filter.Haze.Bind(static haze => haze.Veil).Traverse(target.Read).As()
                from fields in Resampling.Pyramid(target.Extent, target.Source, shaped || measured ? levels : 0, shaped || measured ? levels : 0, (finer, extent, level) =>
                    from next in target.Scope.Scratch(extent, 4 * (1 + pairs * (measured ? 2 : 1)))
                    from encoded in level is 0
                        ? target.Scope.Dispatch(Parameters.Of(record).Called("local_tone_fields", 16L + 4L * references) with { WritesLayers = true }, next, [finer, air])
                        : target.Scope.Dispatch("local_tone_reduce", next, [finer], 4L)
                    select (MPSImage)next)
                from change in toSeq(Range(1, shaped ? levels : 0)).Rev().FoldM(target.Source, (coarser, level) =>
                    from next in target.Scope.Scratch(fields[level].Extent, 1)
                    from encoded in target.Scope.Dispatch(Parameters.Of(record with { gain = Gain(level), coarsest = (level == levels).Flag }).Called("local_tone_collapse", 8L),
                        next, [fields[level].Image, fields[int.Min(level + 1, levels)].Image, coarser])
                    select (MPSImage)next)
                from toned in target.Scope.DispatchSlots(KernelPrograms.Kernel(record with { gain = Gain(0) }, 9L), target.Destination, [
                    Some(target.Source), shaped ? Some(fields[1].Image) : None, shaped ? Some(change) : None, measured ? Some(fields[veil].Image) : None, Some(air), given,
                ])
                select toned).Bracket();

        float Gain(int level) => level < filter.Gains.Count ? filter.Gains[level] : 0f;
    }

    // --- [EQUALIZATION]

    internal static IO<Unit> Equalized(Target target, ImageFilter.Equalized filter)
        => (from valid in IO.lift(Fault.Unless(
                filter.Columns is >= 1 and <= 64 && filter.Rows is >= 1 and <= 64 && filter.Columns <= target.Extent.Width && filter.Rows <= target.Extent.Height
                    && filter.Range.High > filter.Range.Low && (long)target.Extent.Width * target.Extent.Height <= (long)filter.Columns * filter.Rows * CommandStream.GroupBudget && filter.Limit is >= 1f and < float.PositiveInfinity && float.IsFinite(filter.Amount), ImagingReason.Range, filter))
            let record = new Equalization {
                luminance = filter.Working.Luminance, darkest = filter.Range.Low + float.Log2(Metering.MiddleGray), range = filter.Range.High - filter.Range.Low,
                limit = filter.Limit, amount = filter.Amount, columns = (uint)filter.Columns, rows = (uint)filter.Rows,
            }
            from extent in IO.lift(PixelExtent.Validated(256, filter.Columns * filter.Rows))
            from curves in target.Scope.Scratch(extent, 1)
            from counted in target.Scope.Dispatch(Parameters.Of(record).Called("equalization_curves",
                    1L + (long)target.Extent.Width * target.Extent.Height / ((long)extent.Width * extent.Height)) with {
                Collective = Some(ThreadgroupShape.AtMost(nint.MaxValue)),
                Block = (extent.Width, 1),
            }, curves, [target.Source])
            from equalized in target.Dispatch(Parameters.Of(record).Called("equalized", 5L), [target.Source, curves])
            select equalized).Bracket();
}
