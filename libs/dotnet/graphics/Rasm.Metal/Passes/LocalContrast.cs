using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LocalContrast {
    private static readonly PixelExtent s_air = PixelExtent.Validated((int)InternalMetalTypes.airlight_side, (int)InternalMetalTypes.airlight_side).ThrowIfFail();

    internal static IO<Unit> Toned(Target target, ImageFilter.LocalTone filter) {
        const int Most = (int)InternalMetalTypes.local_tone_levels;
        int halvings = BitOperations.Log2((uint)target.Extent.ShortSide);
        int last = int.Min(Most, BitOperations.Log2((uint)int.Max(target.Extent.Width, target.Extent.Height) - 1) + 1);
        int references = int.Max(2, (int)float.Ceiling((filter.Range.High - filter.Range.Low) / filter.Edge) + 1);
        Option<HazeRemoval> haze = filter.Haze.Filter(static removal => removal.Strength is not 0f);
        Option<ToneEqualization> equalization = filter.Equalization.Filter(static tiles => tiles.Amount is not 0f);
        bool shapes = filter.Contrast != Vector2.One || filter.Lift != Vector2.Zero || equalization.IsSome;
        int shared = shapes ? int.Min(last, filter.Base.IfNone(int.Min(halvings - 1, 2 + halvings / 2))) : 0;
        int read = int.Min(last, int.Max(shared, filter.Gains.Map(static (gain, band) => gain is 0f ? 0 : band + 1).Max(0)));
        int veil = haze.Map(removal => int.Min(last, removal.VeilLevel.IfNone(removal.Veil.IsSome ? 0 : int.Max(1, halvings - 6)))).IfNone(0);
        int bases = references / 4 + 1;
        int veils = (references + 1) / 2;
        Parameters record = Parameters.Of(new Local_tone_pass {
            tone = new Local_tone {
                light = new Light_weights { rgb = filter.Working.Luminance }, pivot = float.Log2(filter.Pivot), contrast = filter.Contrast, lift = filter.Lift, reach = filter.Reach,
                detail = filter.Detail, edge = filter.Edge, noise = filter.Noise, darkest = filter.Range.Low, brightest = filter.Range.High,
                equalization = equalization.Map(static tiles => tiles.Parameters(tiles.Range.Low, tiles.Range.High - tiles.Range.Low)).IfNone(default(Tone_equalization)),
                haze = haze.Map(static removal => removal.Parameters(removal.Air.IfNone(Vector3.One))).IfNone(default(Haze)),
            },
            references = (uint)references, levels = (uint)read, @base = (uint)shared, veil = (uint)veil,
        });

        return (from valid in IO.lift(Fault.Unless(
                    target.Extent.ShortSide >= 8 && filter.Edge is > 0f and < float.PositiveInfinity && filter.Range.High > filter.Range.Low && references <= (int)InternalMetalTypes.local_tone_references
                        && filter.Reach is > 0f and < float.PositiveInfinity && filter.Noise is >= 0f and < float.PositiveInfinity && filter.Pivot is > 0f and < float.PositiveInfinity
                        && filter.Base.ForAll(static level => level is >= 0 and <= Most)
                        && filter.Gains.ForAll(float.IsFinite) && Vector4.AllWhereAllBitsSet(Vector4.IsFinite(new Vector4(filter.Contrast, filter.Lift.X, filter.Lift.Y)))
                        && haze.ForAll(static removal => float.IsFinite(removal.Strength) && removal.MinimumTransmission is > 0f and <= 1f && removal.VeilPower is > 0f and <= 64f
                            && removal.VeilLevel.ForAll(static level => level is >= 0 and <= Most))
                        && equalization.ForAll(tiles => tiles.Columns is >= 1 and <= 64 && tiles.Rows is >= 1 and <= 64 && tiles.Columns <= target.Extent.Width && tiles.Rows <= target.Extent.Height
                            && tiles.Range.High > tiles.Range.Low && tiles.Limit is >= 1f and < float.PositiveInfinity && float.IsFinite(tiles.Amount)),
                    ImagingReason.Range, filter))
                from air in haze.Filter(static removal => removal.Air.IsNone).Traverse(_ => Measured()).As()
                from given in haze.Bind(static removal => removal.Veil).Traverse(target.Read).As()
                from curves in equalization.Traverse(Curves).As()
                from levels in Resampling.Pyramid(target.Extent, target.Source, int.Max(read, veil), int.Max(read, veil), (finer, extent, level) =>
                    from next in target.Scope.Scratch(extent, 4 * (bases + (level < veil ? veils : 0)), MPSImageFeatureChannelFormat.Float16)
                    from encoded in level is 0
                        ? target.Scope.DispatchSlots(record.Called("imaging_tone_levels", 16L + 4L * references) with { WritesLayers = true }, next, [Some(finer), air, given])
                        : target.Scope.Dispatch("imaging_tone_reduced", next, [finer], 4L)
                    select (MPSImage)next)
                from toned in target.Scope.DispatchSlots(record.Called("imaging_local_tone", 1L + 9L * read), target.Destination,
                    [Some(target.Source), curves, air, given, .. levels.Tail.Map(static level => Some(level.Image))],
                    inlineWeights: Enumerable.Range(0, int.Max(1, read)).Select(band => band < filter.Gains.Count ? filter.Gains[band] : 0f).ToArray())
                select toned).Bracket();

        IO<MPSImage> Measured()
            => from measured in target.Scope.Scratch(s_air)
               from encoded in target.Scope.Dispatch(record.Called("imaging_airlight", 64L) with {
                   Collective = Some(new ThreadgroupShape(new MTLSize(s_air.Width, s_air.Height, 1))),
                   Block = (s_air.Width, s_air.Height),
               }, measured, [target.Source])
               select (MPSImage)measured;

        IO<MPSImage> Curves(ToneEqualization tiles)
            => from extent in IO.lift(PixelExtent.Validated((int)InternalMetalTypes.tone_curve_bins, tiles.Columns * tiles.Rows))
               from curves in target.Scope.Scratch(extent, 1)
               from counted in target.Scope.Dispatch(record.Called("imaging_tone_curves",
                       1L + long.Min(512L * 512L, (long)target.Extent.Width * target.Extent.Height / extent.Height) / extent.Width) with {
                   Collective = Some(ThreadgroupShape.AtMost(nint.MaxValue)),
                   Block = (extent.Width, 1),
               }, curves, [target.Source])
               select (MPSImage)curves;
    }
}
