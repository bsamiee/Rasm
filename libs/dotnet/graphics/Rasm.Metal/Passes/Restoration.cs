using System.Numerics;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Restoration {
    // --- [FINISHING]

    internal static Work Encode(Finishing field, PixelExtent extent)
        => field switch {
            Finishing.Debanding deband => new Work.Kernel(KernelRecord.Of(new imaging_debanding {
                deband = new() { radius = deband.Radius, threshold = deband.Threshold, dither = deband.Dither, step = deband.Stored }, output = deband.Curve.Parameters(deband.Working),
            }).Called(ShaderFunction.ImagingDeband), [deband.Picture]),
            Finishing.Antialiasing edges => Work.Draw(edges, extent, Smoothed),
            Finishing.EncodeGain encode => KernelRecord.Dispatch(Gains(encode.Map, encode.Gamut.Luminance), encode.Standard, encode.Alternate),
            Finishing.DecodeGain decode => KernelRecord.Dispatch(Gains(decode.Map).Parameters(decode.Weight, decode.Map.PerChannel ? 3u : 1u), decode.Standard, decode.Gain),
        };

    private static IO<Unit> Smoothed(CommandScope scope, Finishing.Antialiasing edges, MPSImage destination)
        => from extent in IO.lift(destination.Dimensions)
           from picture in scope.Image(edges.Picture)
           from kept in edges.Protection.Traverse(scope.Image).As()
           from smoothed in scope.Record(nameof(Planners.imaging_antialiasing_plan), _ => new Antialias {
               light = new Light_weights { rgb = edges.Luminance }, threshold = edges.Threshold, search = (uint)edges.Search, encoded = edges.Encoded.Flag,
           }, extent, ((uint)imaging_antialiasing_role.smooth, destination), [((uint)imaging_antialiasing_role.picture, Some(picture)), ((uint)imaging_antialiasing_role.kept, kept)])
           select smoothed;

    private static Gain_encode Gains(GainMap map, Vector3 luminance = default) {
        Vector3 Lanes(Vector3 values) => map.PerChannel ? values : new Vector3(values.X);
        return new() {
            minimum = Lanes(map.MinimumLogGain), maximum = Lanes(map.MaximumLogGain), gamma = Lanes(map.Gamma), standard_offset = Lanes(map.StandardOffset),
            alternate_offset = Lanes(map.AlternateOffset), luminance = map.PerChannel ? Vector3.Zero : luminance,
        };
    }

    // --- [EXTREMA]

    internal static IO<Unit> Extreme(Target target, ImageFilter.Extremum filter) {
        double slant = filter.Radius * (1d - double.Sqrt(0.5d));
        double side = filter.Radius - 2d * double.Truncate(slant);
        Seq<(double Radius, int Across, int Down)> lines = filter.Shape.Map(
            row: Seq((filter.Radius, 1, 0)), column: Seq((filter.Radius, 0, 1)), square: Seq((filter.Radius, 1, 0), (filter.Radius, 0, 1)),
            octagon: Seq((side, 1, 0), (side, 0, 1), (double.Truncate(slant), 1, 1), (double.Truncate(slant), -1, 1)));
        return IO.lift(Fault.Unless(double.IsFinite(filter.Radius) && double.Abs(filter.Radius) <= int.Max(target.Extent.Width, target.Extent.Height), ImagingReason.Range, filter.Radius))
            .Bind(_ => Extremes(target, lines.Filter(static line => line.Radius is not 0d)));
    }

    private static IO<Unit> Extremes(Target target, Seq<(double Radius, int Across, int Down)> lines)
        => lines switch {
            [] => target.Scope.Copy(target.Source, target.Destination, target.Extent),
            [var only] => Extreme(target, only),
            [var first, ..] => (
                from held in target.Scope.Scratch(target.Extent, format: target.Source.FeatureChannelFormat)
                from encoded in Extreme(target with { Destination = held }, first)
                from finished in Extremes(target with { Source = held }, lines.Tail)
                select finished).Bracket(),
        };

    private static IO<Unit> Extreme(Target target, (double Radius, int Across, int Down) line)
        => (from runs in target.Scope.Scratch(target.Extent, 8, target.Source.FeatureChannelFormat)
            let record = KernelRecord.Of(new Extremum { radius = (float)line.Radius, across = line.Across, down = line.Down })
            from swept in target.Scope.Dispatch(
                record.Called(ShaderFunction.ImagingExtremumRuns) with {
                    Grid = line.Down is 0 ? KernelGrid.Threads(1, target.Extent.Height) : KernelGrid.Threads(target.Extent.Width),
                }, runs, [target.Source])
            from joined in target.Dispatch(record.Called(ShaderFunction.ImagingExtremum), [target.Source, runs])
            select joined).Bracket();

    // --- [NOISE]

    internal static IO<Unit> Quieted(Target target, ImageFilter.NoiseReduction filter) {
        KernelRecord record = KernelRecord.Of(new Noise_reduction {
            noise = filter.Profile.Map(static held => new Noise_profile { shot = held.Shot, read = held.Read }).IfNone(default(Noise_profile)),
            measured = filter.Profile.IsNone.Flag, luminance = filter.Luminance, chroma = filter.Chroma,
        });
        KernelRecord cells = KernelRecord.Of(new Noise_measurement { share = filter.SmoothShare, clipping = filter.Clipping });
        return (from valid in IO.lift(Fault.Unless(
                    filter.Luminance is >= 0f and < float.PositiveInfinity && filter.Chroma is >= 0f and < float.PositiveInfinity && filter.Levels is >= 1 and <= 12
                        && filter.SmoothShare is > 0f and < 1f && filter.Profile.ForAll(static noise => noise.Shot > 0f && noise.Read >= 0f), ImagingReason.Range, filter))
                from profile in filter.Profile.IsSome ? IO.pure(target.Source) : Measured()
                from noisy in target.Scratch
                from stabilized in target.Scope.Dispatch(record.Called(ShaderFunction.ImagingNoiseStabilized), noisy, [target.Source, profile])
                from quiet in Level(noisy, target.Extent, filter.Levels)
                from restored in target.Dispatch(record.Called(ShaderFunction.ImagingNoiseRestored), [quiet, profile, target.Source])
                select restored).Bracket();

        IO<MPSImage> Measured()
            => from profile in target.Scope.Scratch(Statistics.Texel)
               from measured in target.Scope.Dispatch(cells.Called(ShaderFunction.ImagingNoiseMeasurement), profile, [target.Source])
               select (MPSImage)profile;

        IO<MPSImage> Level(MPSImage noisy, PixelExtent extent, int levels)
            => from deviations in target.Scope.Scratch(Statistics.Bounds, 1)
               from measured in target.Scope.Dispatch(cells.Called(ShaderFunction.ImagingNoiseDeviations), deviations, [noisy])
               from filtered in target.Scope.Scratch(extent)
               from smoothed in target.Scope.Dispatch(record.Called(ShaderFunction.ImagingNoiseFiltered), filtered, [noisy, deviations])
               from half in IO.lift(PixelExtent.Validated((extent.Width - 1) / 2 + 1, (extent.Height - 1) / 2 + 1))
               from merged in levels is 1 || half == extent ? IO.pure<MPSImage>(filtered)
                   : from below in Halved(noisy, half)
                     from replaced in Halved(filtered, half)
                     from quieter in Level(below, half, levels - 1)
                     from joined in target.Scope.Scratch(extent)
                     from added in target.Scope.Dispatch(new KernelRecord(ShaderFunction.ImagingNoiseMerged), joined, [filtered, quieter, replaced])
                     select (MPSImage)joined
               select merged;

        IO<MPSImage> Halved(MPSImage finer, PixelExtent extent)
            => from coarse in target.Scope.Scratch(extent)
               from halved in target.Scope.Dispatch(new KernelRecord(ShaderFunction.ImagingNoiseHalved), coarse, [finer])
               select (MPSImage)coarse;
    }

    // --- [DEFECTS]

    internal static IO<Unit> Repaired(Target target, ImageFilter.DefectRepair filter)
        => (from valid in IO.lift(Fault.Unless(
                filter.Threshold is >= 0f and < float.PositiveInfinity && filter.Softness is >= 0f and < float.PositiveInfinity && filter.Isolation is >= 0f and < float.PositiveInfinity
                    && filter.Reach is >= 0f and < float.PositiveInfinity && filter.Dark is >= 0f and <= 1f && filter.Bright is >= 0f and <= 1f, ImagingReason.Range, filter))
            from bounds in filter.Bounds switch {
                DefectBounds.Frames frames => from previous in target.Read(frames.Previous)
                                              from next in target.Read(frames.Next)
                                              select (Previous: previous, Next: next),
                DefectBounds.Small small => from still in target.Scratch
                                            from cleared in Extremes(target with { Destination = still }, [
                                                (small.Radius, 1, 0), (small.Radius, 0, 1), (-2d * small.Radius, 1, 0), (-2d * small.Radius, 0, 1), (small.Radius, 1, 0), (small.Radius, 0, 1)])
                                            select (Previous: (MPSImage)still, Next: (MPSImage)still),
            }
            from found in target.Scope.Scratch(target.Extent, format: MPSImageFeatureChannelFormat.Float16)
            from marked in target.Scope.Dispatch(KernelRecord.Of(filter.Parameters(new Light_weights { rgb = filter.Working.Luminance })).Called(ShaderFunction.ImagingDefectsFound), found, [target.Source, bounds.Previous, bounds.Next])
            from grown in target.Scope.Scratch(target.Extent, format: MPSImageFeatureChannelFormat.Float16)
            from widened in Extreme(new Target(target.Scope, found, grown, target.Extent), new ImageFilter.Extremum(filter.Growth, ExtremumShape.Square))
            from repaired in Filled(target, filter.Bounds is DefectBounds.Frames { Previous: var before, Next: var after } && filter.Filling.Donors.IsEmpty
                ? filter.Filling with { Donors = [new RepairDonor(before, Recorded: true), new RepairDonor(after, Recorded: true)] } : filter.Filling, grown)
            select repaired).Bracket();

    internal static IO<Unit> Filled(Target target, HoleFilling filling, MPSImage holes) {
        int levels = BitOperations.Log2((uint)int.Max(target.Extent.Width, target.Extent.Height) * 2u - 1u);
        return from valid in IO.lift(Fault.Unless(
                   filling.Donors.Count <= InternalMetalTypes.repair_most_donors && filling.Black is > 0f and < float.PositiveInfinity
                       && filling.Donors.ForAll(static donor => Vector2.AllWhereAllBitsSet(Vector2.IsFinite(donor.Offset))
                           && donor.Motion.ForAll(static motion => motion.Field.span is not 0f && float.IsFinite(motion.Seconds))),
                   ImagingReason.Range, filling))
               from filled in filling.Donors.IsEmpty ? Round(target, filling, holes, None, None) : Donated()
               select filled;

        IO<Unit> Donated()
            => (from given in target.Scratch
                from open in target.Scope.Scratch(target.Extent, format: MPSImageFeatureChannelFormat.Float16)
                from donated in Round(target with { Destination = given }, filling, holes, None, Some<MPSImage>(open))
                from filled in Round(target with { Source = given }, filling with { Donors = [] }, open, Some<MPSImage>(open), None)
                select filled).Bracket();

        IO<Unit> Round(Target held, HoleFilling round, MPSImage marks, Option<MPSImage> before, Option<MPSImage> evidence)
            => (from pictures in round.Donors.MapM(donor => held.Scope.Image(donor.Picture)).As()
                from motions in round.Donors.MapM(donor => donor.Motion.Traverse(motion => held.Scope.Image(motion.Vectors)).As()).As()
                let record = KernelRecord.Of(Settings(round))
                let donors = Slots(pictures.Map(Some)) + Slots(motions)
                from known in held.Scratch
                from parted in held.Scope.Dispatch(record.Called(ShaderFunction.ImagingRepairDifferences), known, [Some(held.Source), Some(marks), .. donors])
                from pyramid in toSeq(Range(0, levels)).FoldM(Seq((held.Extent, Image: (MPSImage)known)), (finer, _) => Reduced(held.Scope, finer[^1]).Map(next => finer.Add(next))).As()
                from spread in toSeq(Range(0, levels)).Rev().FoldM(pyramid[^1].Image, (coarse, level) => Joined(pyramid[level], coarse))
                from repaired in held.Scope.Dispatch(record.Called(ShaderFunction.ImagingRepaired), held.Destination,
                    [evidence, Some(held.Source), Some(marks), .. donors, Some(spread), before])
                select repaired).Bracket();

        static Seq<Option<MPSImage>> Slots(Seq<Option<MPSImage>> held) => toSeq(Range(0, InternalMetalTypes.repair_most_donors)).Map(slot => held.At(slot).Flatten());

        static Imaging_repair Settings(HoleFilling round) {
            Imaging_repair settings = new() {
                stage = round.Stage.Map(light: Repair_stage.light, photons: Repair_stage.photons, density: Repair_stage.density), black = round.Black,
                sampling = round.Sampling.Code, donors = (uint)round.Donors.Count,
            };
            return round.Donors.Fold((Settings: settings, Slot: 0), static (state, donor) => {
                Imaging_repair held = state.Settings;
                held.donor[state.Slot] = new Repair_donor {
                    motion = donor.Motion.Map(static motion => motion.Field).IfNone(default(motion_field)), seconds = donor.Motion.Map(static motion => motion.Seconds).IfNone(1f),
                    offset = donor.Offset, evidence = donor.Recorded ? Repair_evidence.recorded : Repair_evidence.copied,
                };
                return (held, state.Slot + 1);
            }).Settings;
        }

        static IO<(PixelExtent Extent, MPSImage Image)> Reduced(CommandScope scope, (PixelExtent Extent, MPSImage Image) finer)
            => from extent in IO.lift(PixelExtent.Validated((finer.Extent.Width + 1) / 2, (finer.Extent.Height + 1) / 2))
               from coarse in scope.Scratch(extent)
               from reduced in scope.Dispatch(new KernelRecord(ShaderFunction.ImagingSpreadReduced), coarse, [finer.Image])
               select (extent, (MPSImage)coarse);

        IO<MPSImage> Joined((PixelExtent Extent, MPSImage Image) fine, MPSImage coarse)
            => from output in target.Scope.Scratch(fine.Extent)
               from joined in target.Scope.Dispatch(new KernelRecord(ShaderFunction.ImagingSpreadJoined), output, [fine.Image, coarse])
               select (MPSImage)output;
    }

    internal static IO<Unit> Defringed(Target target, ImageFilter.FringeRemoval filter)
        => IO.lift(Fault.Unless(filter.Radius is > 0f and < float.PositiveInfinity && filter.Contrast is > 0f and < float.PositiveInfinity && filter.Amount is >= 0f and <= 1f
                && float.IsFinite(filter.Hue) && filter.HueWidth is > 0f and <= 0.5f, ImagingReason.Range, filter))
            .Bind(_ => target.Dispatch(KernelRecord.Of(filter.Parameters(new Light_weights { rgb = filter.Working.Luminance })).Called(ShaderFunction.ImagingFringesRemoved), [target.Source]));

    internal static IO<Unit> Steadied(Target target, ImageFilter.FlickerRemoval filter)
        => from valid in IO.lift(Fault.Unless(filter.Amount is >= 0f and <= 1f && filter.Limit is >= 0f and < float.PositiveInfinity, ImagingReason.Range, filter))
           from levels in target.Scope.Image(filter.Levels)
           from steady in target.Scope.Image(filter.Steady)
           from steadied in target.Dispatch(KernelRecord.Of(filter.Parameters()).Called(ShaderFunction.ImagingFlickerRemoved), [target.Source, levels, steady])
           select steadied;
}
