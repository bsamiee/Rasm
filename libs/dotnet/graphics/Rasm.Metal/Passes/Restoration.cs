using System.ComponentModel;
using System.Numerics;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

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
            Finishing.EncodeGain encode => Mapped(Gains(encode.Map, encode.Gamut.Luminance), encode.Standard, encode.Alternate),
            Finishing.DecodeGain decode => Mapped(Gains(decode.Map, Vector3.One) with { weight = decode.Weight, applied = 1u }, decode.Standard, decode.Gain),
        };

    private static IO<Unit> Smoothed(CommandScope scope, Finishing.Antialiasing edges, MPSImage destination)
        => scope.Record(nameof(Planners.imaging_antialiasing_plan), _ => new Antialias {
            light = new Light_weights { rgb = edges.Luminance }, threshold = edges.Threshold, search = (uint)edges.Search, encoded = edges.Encoded.Flag,
        }, (imaging_antialiasing_role.smooth, destination), [(imaging_antialiasing_role.picture, edges.Picture), (imaging_antialiasing_role.kept, edges.Protection)]);

    private static Work.Kernel Mapped(imaging_gain_map map, Picture standard, Picture other)
        => KernelRecord.Dispatch(KernelRecord.Of(map).Called(ShaderFunction.ImagingGainMapped), standard, other);

    private static imaging_gain_map Gains(GainMap map, Vector3 luminance) {
        Vector3 Lanes(Vector3 values) => map.PerChannel ? values : new Vector3(values.X);
        return new() {
            least = Lanes(map.MinimumLogGain), greatest = Lanes(map.MaximumLogGain), gamma = Lanes(map.Gamma), standard_offset = Lanes(map.StandardOffset),
            alternate_offset = Lanes(map.AlternateOffset), luminance = map.PerChannel ? Vector3.Zero : luminance,
        };
    }

    // --- [EXTREMA]

    internal static IO<Unit> Extreme(Target target, ImageFilter.Extremum filter)
        => target.Scope.Record(nameof(Planners.imaging_extremum_plan), _ => new imaging_extremum {
            radius = (float)filter.Radius,
            shape = filter.Shape.Map(row: imaging_extremum_shape.row, column: imaging_extremum_shape.column, square: imaging_extremum_shape.square, octagon: imaging_extremum_shape.octagon),
        }, (imaging_extremum_role.extreme, target.Destination), [(imaging_extremum_role.picture, target.Source)]);

    // --- [NOISE]

    [Description("Noise of which every size of grain is known, so that nothing has to be measured in the picture")]
    private static Option<NoiseProfile> Known(ImageFilter.NoiseReduction filter) => filter.Profile.Filter(static held => !held.Sizes.IsEmpty);

    internal static IO<Unit> Quieted(Target target, ImageFilter.NoiseReduction filter)
        => from profile in Known(filter).Traverse(held => IO.lift(PixelFrame.Row([
               new Vector4(held.Shot, held.Read, 0f, 1f), .. held.Sizes.Map(static size => new Vector4(size.Light, size.Color, 0f, 1f)),
           ], new PixelContent.Values())).Bind(table => target.Scope.Table(table))).As()
           from quiet in target.Scope.Record(nameof(Planners.imaging_noise_plan), _ => Settings(filter), (imaging_noise_role.quiet, target.Destination), [
               (imaging_noise_role.picture, target.Source), (imaging_noise_role.profile, profile),
           ])
           select quiet;

    internal static IO<Unit> Profiled(Target target, ImageFilter.NoiseReduction filter)
        => target.Scope.Record(nameof(Planners.imaging_noise_plan), _ => Settings(filter), (imaging_noise_role.profile, target.Destination), [(imaging_noise_role.picture, target.Source)],
            size: target.Extent);

    [Description("The plan for the smallest picture that holds every size of grain, which reads as far around a pixel as one for any other")]
    internal static unsafe Fin<PlannedOperation> Planned(ImageFilter.NoiseReduction filter)
        => from levels in Fault.Unless(filter.Levels is >= 1 and <= 12, ImagingReason.Range, filter.Levels).Map(_ => filter.Levels)
           from extent in PixelExtent.Validated(1 << levels, 1 << levels)
           select new PlannedOperation(BundledNativeLibrary.Export(nameof(Planners.imaging_noise_plan)), pins => (nint)pins.Of<imaging_noise>(new[] { Settings(filter) }), extent, [
               new PlannedResource((uint)imaging_noise_role.picture, None, Filled: true),
               .. Known(filter).ToSeq().Map(static _ => new PlannedResource((uint)imaging_noise_role.profile, None, Filled: true)),
           ]) { Wanted = 1UL << (int)imaging_noise_role.quiet };

    private static imaging_noise Settings(ImageFilter.NoiseReduction filter)
        => new() {
            reduction = new Noise_reduction {
                noise = filter.Profile.Map(static held => new Noise_profile { shot = held.Shot, read = held.Read }).IfNone(default(Noise_profile)),
                measured = filter.Profile.IsNone.Flag, luminance = filter.Luminance, chroma = filter.Chroma,
            },
            measurement = new Noise_measurement { share = filter.SmoothShare, clipping = filter.Clipping },
            levels = (uint)Known(filter).Fold(filter.Levels, static (levels, held) => int.Min(levels, held.Sizes.Count)),
        };

    // --- [HOLES]

    internal static IO<Unit> Marked(Target target, ImageFilter.Defects filter)
        => target.Scope.Record(nameof(Planners.imaging_defects_plan), _ => new imaging_defects {
            search = filter.Parameters(new Light_weights { rgb = filter.Working.Luminance }), spots = filter.Spots, growth = filter.Growth,
        }, (imaging_defects_role.marks, target.Destination), [
            (imaging_defects_role.picture, target.Source), (imaging_defects_role.before, filter.Frames.Map(static held => held.Before)), (imaging_defects_role.after, filter.Frames.Map(static held => held.After)),
        ]);

    internal static IO<Unit> Repaired(Target target, ImageFilter.Repair repair) {
        (Option<RepairDonor> first, Option<RepairDonor> second) = (repair.Donors.Head, repair.Donors.Skip(1).Head);
        return (from holes in target.Read(repair.Holes)
                from finished in repair.Evidence ? target.Scratch.Map<MPSImage>(static image => image) : IO.pure(target.Destination)
                from repaired in target.Scope.Record(nameof(Planners.imaging_repair_plan), _ => Settings(repair), target.Extent, Written(finished), [
                    (imaging_repair_role.picture, target.Source), (imaging_repair_role.holes, holes),
                    (imaging_repair_role.first, Shown(first)), (imaging_repair_role.second, Shown(second)),
                    (imaging_repair_role.first_motion, Moved(first)), (imaging_repair_role.second_motion, Moved(second)),
                    (imaging_repair_role.allowed, repair.Patches.Bind(static search => search.Within)),
                ])
                select unit).Bracket();

        Seq<(imaging_repair_role Role, PlannedSource Source)> Written(MPSImage finished)
            => repair.Evidence ? [(imaging_repair_role.repaired, finished), (imaging_repair_role.evidence, target.Destination)] : [(imaging_repair_role.repaired, finished)];

        static Option<Picture> Shown(Option<RepairDonor> donor) => donor.Map(static held => held.Picture);

        static Option<Picture> Moved(Option<RepairDonor> donor) => donor.Bind(static held => held.Motion).Map(static motion => motion.Vectors);
    }

    private static Picture_repair Settings(ImageFilter.Repair repair) {
        PatchSearch search = repair.Patches.IfNone(static () => new PatchSearch(Reach: 0f, Widest: 0f));
        Imaging_repair stated = new() {
            stage = repair.Stage.Map(light: Repair_stage.light, photons: Repair_stage.photons, density: Repair_stage.density), black = repair.Black,
            sampling = repair.Sampling.Code, donors = (uint)repair.Donors.Count,
        };
        return new() {
            repair = repair.Donors.Take(InternalMetalTypes.repair_most_donors).Fold((Stated: stated, Slot: 0), static (state, donor) => {
                Imaging_repair held = state.Stated;
                held.donor[state.Slot] = new Repair_donor {
                    motion = donor.Motion.Map(static motion => motion.Field).IfNone(default(motion_field)), seconds = donor.Motion.Map(static motion => motion.Seconds).IfNone(1f),
                    offset = donor.Offset, evidence = donor.Recorded ? Repair_evidence.recorded : Repair_evidence.copied,
                };
                return (held, state.Slot + 1);
            }).Stated,
            search = new Patch_search {
                along = new Vector2(float.Cos((float)search.Course.Radians), float.Sin((float)search.Course.Radians)), aside = search.Aside.IfNone(search.Reach), reach = search.Reach,
                radius = (uint)search.Radius, faith = search.Faith, spread = search.Spread, seed = search.Seed,
            },
            searches = repair.Patches.IsSome.Flag, widest = search.Widest, rounds = (uint)search.Rounds,
        };
    }

    // --- [LENS_AND_LAMP]

    internal static IO<Unit> Deblurred(Target target, ImageFilter.Deblurred filter)
        => from spread in target.Scope.Image(filter.Spread)
           from taps in spread.Colored
           from restored in target.Scope.Record(nameof(Planners.imaging_deconvolution_plan), _ => new imaging_deconvolution {
               filter = new imaging_restoring_filter { width = (uint)taps.Width, height = (uint)taps.Height, noise = filter.Noise, smoothness = filter.Smoothness },
               overshoot = filter.Overshoot, clipping = filter.Clipping, rounds = (uint)filter.Rounds, across = filter.Border.Code, down = filter.Border.Code,
           }, (imaging_deconvolution_role.restored, target.Destination), [(imaging_deconvolution_role.picture, target.Source), (imaging_deconvolution_role.spread, spread)])
           select restored;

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
