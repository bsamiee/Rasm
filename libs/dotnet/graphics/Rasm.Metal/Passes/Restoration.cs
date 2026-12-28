using System.ComponentModel;
using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Restoration {
    [Description("Largest picture a plan is asked about, where its reach is the same for any size")]
    private static readonly PixelExtent s_widest = PixelExtent.Validated(TexturePool.MaximumExtent, TexturePool.MaximumExtent).ThrowIfFail();

    // --- [GAINS]

    internal static PlannedOperation Stated(GainMapEncoding encode) => Mapped(Gains(encode.Map, encode.Gamut.Luminance), encode.Standard, encode.Alternate);

    internal static PlannedOperation Stated(GainMapDecoding decode)
        => Mapped(Gains(decode.Map, Vector3.One) with { weight = decode.Weight, applied = 1u, origin = decode.Window.Corner, whole = decode.Window.Size }, decode.Standard, decode.Gain);

    private static PlannedOperation Mapped(imaging_gain_map map, Picture standard, Picture other)
        => PlannedOperation.Of(nameof(Planners.imaging_gain_map_plan), map, imaging_gain_map_role.mapped, [(imaging_gain_map_role.standard, standard), (imaging_gain_map_role.other, other)]);

    private static imaging_gain_map Gains(GainMap map, Vector3 luminance) {
        Vector3 Lanes(Vector3 values) => map.PerChannel || map.ChannelMetadata ? values : new Vector3(values.X);
        float direction = map.StandardHeadroom > map.AlternateHeadroom ? -1f : 1f;
        return new() {
            least = direction * Lanes(map.MinimumLogGain), greatest = direction * Lanes(map.MaximumLogGain), gamma = Lanes(map.Gamma), standard_offset = Lanes(map.StandardOffset),
            alternate_offset = Lanes(map.AlternateOffset), luminance = map.PerChannel ? Vector3.Zero : luminance,
        };
    }

    // --- [NOISE]

    [Description("Noise of which every size of grain is known, so that nothing has to be measured in the picture")]
    private static Option<NoiseProfile> Known(NoiseReduction filter) => filter.Profile.Filter(static held => !held.Sizes.IsEmpty);

    internal static Fin<PlannedOperation> Stated(NoiseReduction filter, Picture input, PixelExtent size)
        => Known(filter).Traverse(Row).As().Map(profile => PlannedOperation.Of(nameof(Planners.imaging_noise_plan), Settings(filter), imaging_noise_role.quiet, [
            (imaging_noise_role.picture, input), (imaging_noise_role.profile, profile), (imaging_noise_role.strength, filter.Strength),
        ]) with { Size = size.Fitted(s_widest) });

    [Description("Noise as the row every plan reads it from")]
    private static Fin<Picture> Row(NoiseProfile noise) => Picture.Table([new Vector4(noise.Shot, noise.Read, 0f, 1f), .. noise.Sizes.Map(static size => new Vector4(size.Light, size.Color, 0f, 1f))]);

    [Description("The noise of a picture, its strength and then its power at each size of grain")]
    internal static PlannedOperation Profiled(NoiseReduction filter, PlannedSource input)
        => PlannedOperation.Of(nameof(Planners.imaging_noise_plan), Settings(filter), imaging_noise_role.profile, [(imaging_noise_role.picture, input)]);

    private static imaging_noise Settings(NoiseReduction filter)
        => new() {
            reduction = new imaging_noise_reduction {
                noise = filter.Profile.Map(static held => new imaging_noise_profile { shot = held.Shot, read = held.Read }).IfNone(default(imaging_noise_profile)),
                measured = filter.Profile.IsNone.Flag, luminance = filter.Luminance, chroma = filter.Chroma,
            },
            measurement = new imaging_noise_measurement { share = filter.SmoothShare, clipping = filter.Clipping },
            levels = (uint)Known(filter).Fold(filter.Levels, static (levels, held) => int.Min(levels, held.Sizes.Count)),
        };

    // --- [HOLES]

    internal static PlannedOperation Stated(DefectSearch filter, Picture input, PixelExtent size)
        => PlannedOperation.Of(nameof(Planners.imaging_defects_plan),
            new imaging_defects { search = filter.Parameters(filter.Working.Weights), spots = filter.Spots, growth = filter.Growth }, imaging_defects_role.marks, [
                (imaging_defects_role.picture, input), (imaging_defects_role.before, filter.Frames.Map(static held => held.Before.Picture)), (imaging_defects_role.after, filter.Frames.Map(static held => held.After.Picture)),
                (imaging_defects_role.before_motion, filter.Frames.Bind(static held => held.Before.Motion)), (imaging_defects_role.after_motion, filter.Frames.Bind(static held => held.After.Motion)),
                (imaging_defects_role.kept, filter.Kept),
            ]) with { Size = size.Fitted(s_widest) };

    internal static Fin<PlannedOperation> Stated(RepairFilter repair, Picture input, PixelExtent size)
        => repair.Noise.Filter(_ => repair.Grain > 0f).Traverse(Row).As().Map(noise => PlannedOperation.Of(nameof(Planners.imaging_repair_plan), Settings(repair),
            repair.Result.Map(picture: imaging_repair_role.repaired, evidence: imaging_repair_role.evidence, places: imaging_repair_role.places), [
                (imaging_repair_role.picture, input), (imaging_repair_role.holes, repair.Holes),
                .. repair.Donors.Zip(Seq((Picture: imaging_repair_role.first, Motion: imaging_repair_role.first_motion), (Picture: imaging_repair_role.second, Motion: imaging_repair_role.second_motion)))
                    .Bind(static row => Seq((row.Second.Picture, new PlannedSource(row.First.Picture)), (row.Second.Motion, new PlannedSource(row.First.Motion.Map(static motion => motion.Vectors))))),
                (imaging_repair_role.allowed, repair.Patches.Bind(static search => search.Within)), (imaging_repair_role.places, repair.Patches.Bind(static search => search.Places)),
                (imaging_repair_role.noise, noise),
            ]) with { Size = size.Fitted(s_widest) });

    private static imaging_picture_repair Settings(RepairFilter repair) {
        PatchSearch search = repair.Patches.IfNone(static () => new PatchSearch(Reach: 0f));
        imaging_repair stated = new() {
            stage = repair.Stage.Map(light: imaging_repair_stage.light, photons: imaging_repair_stage.photons, density: imaging_repair_stage.density), black = repair.Black,
            sampling = repair.Sampling, donors = (uint)repair.Donors.Count,
        };
        return new() {
            repair = repair.Donors.Take(InternalMetalTypes.imaging_repair_most_donors).Fold((Stated: stated, Slot: 0), static (state, donor) => {
                imaging_repair held = state.Stated;
                held.donor[state.Slot] = new imaging_repair_donor {
                    motion = donor.Motion.Map(static motion => motion.Field).IfNone(default(shading_motion_field)), seconds = donor.Motion.Map(static motion => motion.Seconds).IfNone(1f),
                    offset = donor.Offset, evidence = donor.Recorded ? imaging_repair_evidence.recorded : imaging_repair_evidence.copied,
                };
                return (held, state.Slot + 1);
            }).Stated,
            search = new imaging_patch_search {
                along = new Vector2(float.Cos((float)search.Course.Radians), float.Sin((float)search.Course.Radians)), aside = search.Aside.IfNone(search.Reach), reach = search.Reach,
                radius = (uint)search.Radius, faith = search.Faith, spread = search.Spread, seed = search.Seed,
            },
            searches = repair.Patches.IsSome.Flag, widest = repair.Widest.IfNone(0f), rounds = (uint)search.Rounds, origin = repair.Origin.Parameters(),
            grain = new imaging_repair_grain {
                amount = repair.Grain, sizes = (uint)repair.Noise.Map(static held => held.Sizes.Count).IfNone(0), measurement = new imaging_noise_measurement { share = 0.1f, clipping = 0.95f },
            },
        };
    }

    // --- [LENS_AND_LAMP]

    internal static Fin<PlannedOperation> Stated(DeblurFilter filter, Picture input, PixelExtent size, Func<Picture, Fin<IMTLTexture>> textures) {
        (Option<Picture> spread, int columns, int rows) = filter.Blur switch {
            Picture picture => (Some(picture), 0, 0),
            BlurSheet sheet => (Some(sheet.Spreads), sheet.Columns, sheet.Rows),
            ShakenBlur or CornerBlur => (Option<Picture>.None, 0, 0),
        };
        return spread.Traverse(Taps).As().Map(taps => PlannedOperation.Of(nameof(Planners.imaging_deconvolution_plan), new imaging_deconvolution {
            filter = new imaging_restoring_filter {
                width = taps.Map(held => (uint)(held.Width / int.Max(1, columns))).IfNone(0u), height = taps.Map(held => (uint)(held.Height / int.Max(1, rows))).IfNone(0u), noise = filter.Noise, smoothness = filter.Smoothness,
            },
            overshoot = filter.Overshoot, clipping = filter.Clipping, rounds = (uint)filter.Rounds, across = filter.Border, down = filter.Border,
            shake = filter.Blur is ShakenBlur { Way: var way } ? way : Vector2.Zero, turn = filter.Blur is ShakenBlur { Turn: var turn } ? turn : 0f,
            corners = filter.Blur is CornerBlur { Deviation: var deviation } ? deviation : 0f, columns = (uint)columns, rows = (uint)rows,
            origin = filter.Window.Corner, whole = filter.Window.Size,
        }, imaging_deconvolution_role.restored, [
            (imaging_deconvolution_role.picture, input), (imaging_deconvolution_role.spread, spread), (imaging_deconvolution_role.strength, filter.Strength),
        ])
            .Asking(prepared: [imaging_deconvolution_role.filter, imaging_deconvolution_role.spectrum]) with { Size = size.Fitted(s_widest) });

        Fin<PixelExtent> Taps(Picture drawn)
            => drawn switch {
                Picture.Generated generated => generated.Extent,
                Picture.Image { Source: PixelSource.Frame { Data.Extent: var extent } } => extent,
                Picture.Transformed point => Taps(point.Input),
                _ => textures(drawn).Bind(static texture => texture.Dimensions),
            };
    }
}
