using System.ComponentModel;
using System.Numerics;
using Metal;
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
    [Description("Largest picture a plan is asked about, where its reach is the same for any size")]
    private static readonly PixelExtent s_widest = PixelExtent.Validated(TexturePool.MaximumExtent, TexturePool.MaximumExtent).ThrowIfFail();

    // --- [FINISHING]

    internal static Work Debanded(Finishing.Debanding deband)
        => KernelRecord.Dispatch(KernelRecord.Of(new imaging_debanding {
            deband = new() { radius = deband.Radius, threshold = deband.Threshold, dither = deband.Dither, step = deband.Stored }, output = deband.Curve.Parameters(deband.Working),
            origin = deband.Origin.Parameters(),
        }).Called(ShaderFunction.ImagingDeband), deband.Picture);

    internal static Work Encoded(Finishing.EncodeGain encode) => Mapped(Gains(encode.Map, encode.Gamut.Luminance), encode.Standard, encode.Alternate);

    internal static Work Decoded(Finishing.DecodeGain decode) => Mapped(Gains(decode.Map, Vector3.One) with { weight = decode.Weight, applied = 1u }, decode.Standard, decode.Gain);

    private static Work.Kernel Mapped(imaging_gain_map map, Picture standard, Picture other)
        => KernelRecord.Dispatch(KernelRecord.Of(map).Called(ShaderFunction.ImagingGainMapped), standard, other);

    private static imaging_gain_map Gains(GainMap map, Vector3 luminance) {
        Vector3 Lanes(Vector3 values) => map.PerChannel ? values : new Vector3(values.X);
        return new() {
            least = Lanes(map.MinimumLogGain), greatest = Lanes(map.MaximumLogGain), gamma = Lanes(map.Gamma), standard_offset = Lanes(map.StandardOffset),
            alternate_offset = Lanes(map.AlternateOffset), luminance = map.PerChannel ? Vector3.Zero : luminance,
        };
    }

    // --- [NOISE]

    [Description("Noise of which every size of grain is known, so that nothing has to be measured in the picture")]
    private static Option<NoiseProfile> Known(ImageFilter.NoiseReduction filter) => filter.Profile.Filter(static held => !held.Sizes.IsEmpty);

    internal static Fin<PlannedOperation> Stated(ImageFilter.NoiseReduction filter, Picture input, PixelExtent size)
        => Known(filter).Traverse(static held => PixelFrame.Row([new Vector4(held.Shot, held.Read, 0f, 1f), .. held.Sizes.Map(static size => new Vector4(size.Light, size.Color, 0f, 1f))], new PixelContent.Values()).Map(Picture.Of)).As()
            .Map(profile => PlannedOperation.Of(nameof(Planners.imaging_noise_plan), Settings(filter), imaging_noise_role.quiet, [(imaging_noise_role.picture, input), (imaging_noise_role.profile, profile)]) with { Size = size.Fitted(s_widest) });

    [Description("The noise of a picture, its strength and then its power at each size of grain")]
    internal static PlannedOperation Profiled(ImageFilter.NoiseReduction filter, PlannedSource input)
        => PlannedOperation.Of(nameof(Planners.imaging_noise_plan), Settings(filter), imaging_noise_role.profile, [(imaging_noise_role.picture, input)]);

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

    internal static PlannedOperation Stated(ImageFilter.Defects filter, Picture input, PixelExtent size)
        => PlannedOperation.Of(nameof(Planners.imaging_defects_plan),
            new imaging_defects { search = filter.Parameters(filter.Working.Weights), spots = filter.Spots, growth = filter.Growth }, imaging_defects_role.marks, [
                (imaging_defects_role.picture, input), (imaging_defects_role.before, filter.Frames.Map(static held => held.Before.Picture)), (imaging_defects_role.after, filter.Frames.Map(static held => held.After.Picture)),
                (imaging_defects_role.before_motion, filter.Frames.Bind(static held => held.Before.Motion)), (imaging_defects_role.after_motion, filter.Frames.Bind(static held => held.After.Motion)),
            ]) with { Size = size.Fitted(s_widest) };

    internal static PlannedOperation Stated(ImageFilter.Repair repair, Picture input, PixelExtent size)
        => PlannedOperation.Of(nameof(Planners.imaging_repair_plan), Settings(repair),
            repair.Result.Map(picture: imaging_repair_role.repaired, evidence: imaging_repair_role.evidence, places: imaging_repair_role.places), [
                (imaging_repair_role.picture, input), (imaging_repair_role.holes, repair.Holes),
                .. repair.Donors.Zip(Seq((Picture: imaging_repair_role.first, Motion: imaging_repair_role.first_motion), (imaging_repair_role.second, imaging_repair_role.second_motion)))
                    .Bind(static row => Seq((row.Second.Picture, new PlannedSource(row.First.Picture)), (row.Second.Motion, new PlannedSource(row.First.Motion.Map(static motion => motion.Vectors))))),
                (imaging_repair_role.allowed, repair.Patches.Bind(static search => search.Within)), (imaging_repair_role.places, repair.Patches.Bind(static search => search.Places)),
            ]) with { Size = size.Fitted(s_widest) };

    private static Picture_repair Settings(ImageFilter.Repair repair) {
        PatchSearch search = repair.Patches.IfNone(static () => new PatchSearch(Reach: 0f));
        Imaging_repair stated = new() {
            stage = repair.Stage.Map(light: Repair_stage.light, photons: Repair_stage.photons, density: Repair_stage.density), black = repair.Black,
            sampling = repair.Sampling, donors = (uint)repair.Donors.Count,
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
            searches = repair.Patches.IsSome.Flag, widest = repair.Widest.IfNone(0f), rounds = (uint)search.Rounds, origin = repair.Origin.Parameters(),
        };
    }

    // --- [LENS_AND_LAMP]

    internal static Fin<PlannedOperation> Stated(ImageFilter.Deblurred filter, Picture input, PixelExtent size, Func<Picture, Fin<IMTLTexture>> textures) {
        Option<Picture> spread = filter.Blur is Picture picture ? Some(picture) : None;
        return spread.Traverse(Taps).As().Map(taps => PlannedOperation.Of(nameof(Planners.imaging_deconvolution_plan), new imaging_deconvolution {
            filter = new imaging_restoring_filter {
                width = taps.Map(static held => (uint)held.Width).IfNone(0u), height = taps.Map(static held => (uint)held.Height).IfNone(0u), noise = filter.Noise, smoothness = filter.Smoothness,
            },
            overshoot = filter.Overshoot, clipping = filter.Clipping, rounds = (uint)filter.Rounds, across = filter.Border, down = filter.Border,
            shake = filter.Blur is Vector2 way ? way : Vector2.Zero,
        }, imaging_deconvolution_role.restored, [(imaging_deconvolution_role.picture, input), (imaging_deconvolution_role.spread, spread)])
            .Asking(prepared: [imaging_deconvolution_role.filter, imaging_deconvolution_role.spectrum]) with { Size = size.Fitted(s_widest) });

        Fin<PixelExtent> Taps(Picture drawn)
            => drawn switch {
                Picture.Generated generated => generated.Extent,
                Picture.Image { Source: PixelSource.Frame { Data.Extent: var extent } } => extent,
                Picture.Point point => Taps(point.Input),
                _ => textures(drawn).Bind(static texture => PixelExtent.Validated((int)texture.Width, (int)texture.Height)),
            };
    }
}
