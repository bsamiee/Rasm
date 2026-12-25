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
    private static readonly PixelExtent s_unit = PixelExtent.Validated(1, 1).ThrowIfFail();

    // --- [LOCAL_TONE]

    internal static IO<Unit> Toned(Target target, ImageFilter.LocalTone filter) {
        int references = int.Max(2, (int)float.Ceiling((filter.Range.High - filter.Range.Low) / filter.Edge) + 1);
        int pairs = (references + 1) / 2;
        int levels = int.Max(2, int.Min(BitOperations.Log2((uint)target.Extent.ShortSide) - 1, int.Max(filter.Gains.Count - 1, 2 + BitOperations.Log2((uint)target.Extent.ShortSide) / 2)));
        int veil = filter.Haze.Map(haze => int.Clamp((int)double.Round(double.Log2(target.Extent.ShortSide * haze.VeilShare)), 1, levels)).IfNone(1);
        Local_tone record = new() {
            luminance = filter.Working.Luminance, pivot = float.Log2(Metering.MiddleGray), contrast = filter.Contrast, lift = filter.Lift, reach = filter.Reach,
            detail = filter.Detail, edge = filter.Edge, noise = filter.Noise, first_reference = filter.Range.Low, reference_spacing = filter.Edge,
            references = (uint)references, measured_air = filter.Haze.Exists(static haze => haze.Air.IsNone).Flag, veil_level = (uint)veil,
            veil_power = filter.Haze.Map(static haze => haze.VeilPower).IfNone(1f),
            haze = filter.Haze.Map(static haze => new Haze {
                air = haze.Air.IfNone(Vector3.One), strength = haze.Strength, minimum_transmission = haze.MinimumTransmission, air_tolerance = haze.AirTolerance,
            }).IfNone(default(Haze)),
        };

        return (from valid in IO.lift(Fault.Unless(
                    target.Extent.ShortSide >= 8 && filter.Edge is > 0f and < float.PositiveInfinity && filter.Range.High > filter.Range.Low && references <= 64
                        && filter.Reach is > 0f and < float.PositiveInfinity && filter.Noise is >= 0f and < float.PositiveInfinity
                        && filter.Gains.ForAll(float.IsFinite) && Vector4.AllWhereAllBitsSet(Vector4.IsFinite(new Vector4(filter.Contrast, filter.Lift.X, filter.Lift.Y)))
                        && filter.Haze.ForAll(static haze => float.IsFinite(haze.Strength) && haze.MinimumTransmission is > 0f and <= 1f && haze.VeilPower is >= 1f and <= 64f),
                    ImagingReason.Range, filter))
                from air in filter.Haze.Filter(static haze => haze.Air.IsNone).Match(
                    Some: haze => from measured in target.Scope.Scratch(s_air)
                                  from encoded in target.Scope.Dispatch(Parameters.Of(new Airlight {
                                      spread = haze.Spread, selectivity = haze.Selectivity, smoothness = haze.Smoothness, clipping = haze.Clipping,
                                  }).Called("airlight", 64L) with { GroupLimit = Some(new MTLSize(32, 32, 1)), Block = (32, 32) }, measured, [target.Source])
                                  select (MPSImage)measured,
                    None: () => IO.pure(target.Source))
                from fields in Resampling.Pyramid(target.Extent, target.Source, levels, levels, (finer, extent, level) =>
                    from next in target.Scope.Scratch(extent, 4 * (1 + pairs * (filter.Haze.IsSome ? 2 : 1)))
                    from encoded in level is 0
                        ? target.Scope.Dispatch(Parameters.Of(record).Called("local_tone_fields", 16L + 4L * references), next, [finer, air])
                        : target.Scope.Dispatch("local_tone_reduce", next, [finer], 4L * pairs)
                    select (MPSImage)next)
                from change in toSeq(Range(1, levels)).Rev().FoldM(target.Source, (coarser, level) =>
                    from next in target.Scope.Scratch(fields[level].Extent, 1)
                    from encoded in target.Scope.Dispatch(Parameters.Of(record with { gain = Gain(level), coarsest = (level == levels).Flag }).Called("local_tone_collapse", 8L),
                        next, [fields[level].Image, fields[int.Min(level + 1, levels)].Image, coarser])
                    select (MPSImage)next)
                from toned in target.Dispatch(Parameters.Of(record with { gain = Gain(0) }).Called("local_tone", 9L),
                    [target.Source, fields[1].Image, change, fields[veil].Image, air])
                select toned).Bracket();

        float Gain(int level) => level < filter.Gains.Count ? filter.Gains[level] : 0f;
    }

    // --- [EQUALIZATION]

    internal static IO<Unit> Equalized(Target target, ImageFilter.Equalized filter)
        => (from valid in IO.lift(Fault.Unless(
                filter.Columns is >= 1 and <= 64 && filter.Rows is >= 1 and <= 64 && filter.Columns <= target.Extent.Width && filter.Rows <= target.Extent.Height
                    && filter.Range.High > filter.Range.Low && filter.Limit is >= 1f and < float.PositiveInfinity && float.IsFinite(filter.Amount), ImagingReason.Range, filter))
            let record = new Equalization {
                luminance = filter.Working.Luminance, darkest = filter.Range.Low + float.Log2(Metering.MiddleGray), range = filter.Range.High - filter.Range.Low,
                limit = filter.Limit, amount = filter.Amount, columns = (uint)filter.Columns, rows = (uint)filter.Rows,
            }
            from extent in IO.lift(PixelExtent.Validated(256, filter.Columns * filter.Rows))
            from curves in target.Scope.Scratch(extent, 1)
            from counted in target.Scope.Dispatch(Parameters.Of(record).Called("equalization_curves",
                    1L + (long)target.Extent.Width * target.Extent.Height / ((long)extent.Width * extent.Height)) with {
                GroupLimit = Some(new MTLSize(nint.MaxValue, 1, 1)), Block = (extent.Width, 1),
            }, curves, [target.Source])
            from equalized in target.Dispatch(Parameters.Of(record).Called("equalized", 5L), [target.Source, curves])
            select equalized).Bracket();

    // --- [COLOR_MATCH]

    internal static IO<Unit> Matched(CommandScope scope, Imaging.Effects.Matching.Lattice match, MPSImage destination)
        => (from source in scope.Image(match.Source)
            from references in match.References.MapM(scope.Image)
            from curveExtent in IO.lift(PixelExtent.Validated(256, 1))
            from extent in IO.lift(PixelExtent.Validated((int)destination.Width, (int)destination.Height))
            from curve in scope.Scratch(curveExtent, 1)
            from first in scope.Scratch(extent)
            from settled in toSeq(Range(0, match.Rounds)).FoldM(first, (prior, round) => scope.Chain(extent, prior, (held, next) =>
                from _ in IO.pure(unit)
                let record = new Color_match_round { round = (uint)round, seed = match.Seed, adaptation = match.Adaptation, span = match.Span, clipping = match.Clipping }
                from measured in scope.Dispatch(Parameters.Of(record).Called("color_match_curve", 2L * 96L * 96L / 256L) with {
                    GroupLimit = Some(new MTLSize(nint.MaxValue, 1, 1)), Block = (256, 1),
                }, curve, [source, references[round % references.Count], held])
                from moved in scope.Dispatch(record, "color_match_displaced", next, [held, curve])
                select moved))
            from smoothed in toSeq(Range(1, match.Smoothing)).FoldM(settled, (prior, _) => scope.Chain(extent, prior, (held, next) =>
                scope.Dispatch("color_match_smoothed", next, [held], 7L)))
            from copied in scope.Copy(smoothed, destination, extent)
            select copied).Bracket();

    private static IO<Unit> Dispatch<T>(this CommandScope scope, T record, string entry, MPSImage destination, Seq<MPSImage> inputs) where T : unmanaged
        => scope.Dispatch(Parameters.Of(record).Called(entry), destination, inputs);
}
