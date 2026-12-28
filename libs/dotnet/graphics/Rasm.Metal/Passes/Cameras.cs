using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Lenses {
    internal static IO<Unit> Defocused(Target target, ImageFilter.Defocused pass)
        => target.Scope.Record(nameof(Planners.imaging_defocus_plan), _ => Stated(pass, target.Extent), (Wanted(pass), target.Destination), [
            (imaging_defocus_role.scene, target.Source), .. Given(pass).Map(static row => (row.Role, new PlannedSource(row.Picture))),
        ], Some(target.Extent));

    internal static PlannedOperation Planned(ImageFilter.Defocused pass, PixelExtent size)
        => PlannedOperation.Asked(nameof(Planners.imaging_defocus_plan), _ => Stated(pass, size), size, Wanted(pass), [
            imaging_defocus_role.scene, .. Given(pass).Filter(static row => row.Picture.IsSome).Map(static row => row.Role),
        ]);

    private static imaging_defocus_role Wanted(ImageFilter.Defocused pass) => pass.Gives.Map(Spread).IfNone(imaging_defocus_role.picture);

    private static imaging_defocus_role Spread((bool Front, bool Radius) far)
        => far switch {
            (true, false) => imaging_defocus_role.front,
            (true, true) => imaging_defocus_role.front_radius,
            (false, false) => imaging_defocus_role.back,
            (false, true) => imaging_defocus_role.back_radius,
        };

    private static Seq<(imaging_defocus_role Role, Option<Picture> Picture)> Given(ImageFilter.Defocused pass)
        => [
            (imaging_defocus_role.depth, pass.Depth), (imaging_defocus_role.radius, pass.Radii), (imaging_defocus_role.share, pass.Share), (imaging_defocus_role.behind, pass.Behind), (imaging_defocus_role.aperture, pass.Opening),
            .. pass.Far.AsIterable().Map(static row => (Spread(row.Key), Some(row.Value))),
        ];

    private static imaging_defocus_shot Stated(ImageFilter.Defocused pass, PixelExtent size) {
        float radius = (float)(pass.Radius / pass.Window.Map(static held => held.Extent).IfNone(size).Height);
        return new() {
            defocus = new imaging_defocus {
                lens = pass.Lens.Map(static held => new Rasm.Imaging.Shading.Lens { projection = held.View.Parameters(), focus = held.Focus.Parameters() }).IfNone(default(Rasm.Imaging.Shading.Lens)) with {
                    pupil = pass.Pupil.Parameters(),
                    glass = pass.Glass.Parameters(),
                    widest = pass.Widest,
                    closing = pass.Closing.Parameters(),
                },
                zone = new Vector2((float)pass.Zone.Before.Meters, (float)pass.Zone.Behind.Meters), strength = pass.Strength,
                channel_scale = pass.ChannelScale, radius = radius, limit = float.Min(float.Abs(radius), 1f), highlights = pass.Highlights,
                detail = pass.Detail, highlight_detail = pass.HighlightDetail, border = pass.Border.Code,
            },
            halvings = (uint)pass.Halvings, origin = pass.Window.Corner, whole = pass.Window.Size,
        };
    }

    internal static IO<Unit> Glared(Target target, ImageFilter.Glare pass)
        => target.Scope.Record(nameof(Planners.imaging_glare_plan), pins => Stated(pass, pins), (pass.Gathers ? imaging_glare_role.far : imaging_glare_role.picture, target.Destination), [
            (imaging_glare_role.scene, target.Source), (imaging_glare_role.coverage, pass.From), (imaging_glare_role.distance, pass.Distance), (imaging_glare_role.dirt, pass.Soil),
            (imaging_glare_role.far, pass.Gathers ? None : pass.Far),
        ]);

    internal static PlannedOperation Planned(ImageFilter.Glare pass, PixelExtent size)
        => PlannedOperation.Asked(nameof(Planners.imaging_glare_plan), pins => Stated(pass, pins), size, imaging_glare_role.picture, [
            imaging_glare_role.scene, .. pass.Far.Map(static _ => imaging_glare_role.far).ToSeq(),
        ]);

    private static imaging_glare_scene Stated(ImageFilter.Glare pass, PinnedMemory pins)
        => pass.Scene.Parameters(
            glare_spread: default(imaging_glare_spread), glare_radian: (float)pass.Radian, glare_stored: default(shading_color_encoding), glare_destination: default(shading_color_encoding),
            halvings: (uint)pass.Halvings, origin: pass.Window.Corner, whole: pass.Window.Size, working: pass.Working, pins: pins);

    internal static IO<Unit> Selected(Target target, ImageFilter.BrightPass pass)
        => target.Scope.Record(nameof(Planners.imaging_glare_plan), _ => new imaging_glare_scene {
            glare = new imaging_glare { threshold = pass.Threshold, knee = pass.Knee, highlights = pass.Highlights, tint = Vector3.One, opacity = 1f }, strength = 1f, size = 1f,
        }, (imaging_glare_role.source, target.Destination), [(imaging_glare_role.scene, target.Source), (imaging_glare_role.coverage, pass.From)]);

    internal static IO<Unit> Spread(CommandScope scope, ProceduralField.Spread spread, MPSImage destination)
        => spread.Function switch {
            PointSpread.Diffraction star => scope.Record(nameof(Planners.imaging_diffraction_plan), _ => star.Star.Parameters(spread.Frame, star.Working), (imaging_diffraction_role.picture, destination), [(imaging_diffraction_role.aperture, star.Opening)]),
            PointSpread.Bokeh bokeh => scope.Record(nameof(Planners.imaging_defocus_plan), _ => new imaging_defocus_shot {
                defocus = new imaging_defocus {
                    lens = new Rasm.Imaging.Shading.Lens { pupil = bokeh.Pupil.Parameters(), glass = bokeh.Glass.Parameters() }, channel_scale = bokeh.Widest is 0f ? Vector4.Zero : bokeh.Radii / bokeh.Widest,
                },
                shapes = new imaging_defocus_shapes { radii = new Vector2(bokeh.Widest), columns = 1, rows = 1 },
            }, (imaging_defocus_role.shapes, destination)),
        };
}

internal static class Flares {
    internal static IO<Unit> Drawn(CommandScope scope, ProceduralField.Flare flare, MPSImage destination)
        => scope.Record(nameof(Planners.imaging_flare_plan), pins => Stated(flare, pins), (imaging_flare_role.light, destination), [
            (imaging_flare_role.scene, flare.Scene), (imaging_flare_role.coverage, flare.From), (imaging_flare_role.depth, flare.Depth), (imaging_flare_role.aperture, flare.Opening),
        ]);

    private static unsafe imaging_flare_scene Stated(ProceduralField.Flare flare, PinnedMemory pins) {
        FlareScene settings = flare.Settings;
        shading_camera_pose camera = flare.Camera.Map(static held => held.Parameters()).IfNone(default(shading_camera_pose));
        imaging_lamp[] lamps = [.. flare.Lamps.Map(lamp => {
            Anchor_parameters seen = new() { camera = camera, flags = lamp.Foremost ? imaging_anchor_flags.foremost : imaging_anchor_flags.none };
            return lamp.Lamp.Parameters(anchor: lamp.Place.Match(
                Left: pixel => seen with { position = pixel }, Right: target => seen with { target = target, flags = seen.flags | imaging_anchor_flags.target }));
        })];
        imaging_flare_scene scene = settings.Parameters(
            flare_lens_projection: flare.View.Map(static view => view.Parameters()).IfNone(default(shading_camera_lens)), flare_lens_pupil_iris_circumradius: settings.Flare.Lens.Pupil.Iris.Circumradius,
            flare_lens_glass_seed: new HashSeed(settings.Flare.Lens.Glass.Seed, 0u, 0u).Parameters(), flare_seconds: flare.Seconds, flare_elements: (uint)settings.Elements.Count,
            lamps: new imaging_lamp_rows { first = pins.Of<imaging_lamp>(lamps), count = (uint)lamps.Length }, shafts_lamp: default(imaging_lamp), shafts_seed: flare.Draw.Parameters(),
            halvings: (uint)flare.Halvings, origin: flare.Window.Corner, whole: flare.Window.Size, pins: pins, working: flare.Working);
        return lamps is [] ? scene with { shafts = default(imaging_shafts) } : scene;
    }
}

internal static class Sensors {
    internal static IO<Unit> Captured(Target target, ImageFilter.Captured pass)
        => target.Scope.Record(nameof(Planners.imaging_sensor_plan), _ => Stated(pass), (Wanted(pass), target.Destination), [
            (imaging_sensor_role.scene, target.Source), (imaging_sensor_role.infrared, pass.Infrared), (imaging_sensor_role.lamp, pass.Lamp), (imaging_sensor_role.columns, pass.Columns),
        ], Some(target.Extent));

    internal static PlannedOperation Planned(ImageFilter.Captured pass, PixelExtent size)
        => PlannedOperation.Asked(nameof(Planners.imaging_sensor_plan), _ => Stated(pass), size, Wanted(pass), [
            imaging_sensor_role.scene, .. pass.Columns.Map(static _ => imaging_sensor_role.columns).ToSeq(),
        ]);

    private static imaging_sensor_role Wanted(ImageFilter.Captured pass) => pass.Result.Map(
        picture: imaging_sensor_role.picture, raw: imaging_sensor_role.raw, developed: imaging_sensor_role.developed, columns: imaging_sensor_role.columns);

    private static imaging_sensor_capture Stated(ImageFilter.Captured pass)
        => pass.Camera.Parameters(working: pass.Working, seed: pass.Frame.Parameters(), origin: pass.Window.Corner, whole: pass.Window.Size);
}

internal static class PictureWindows {
    extension(Option<(PixelExtent Extent, Point Origin)> window) {
        internal metal_grid_origin Corner => window.Map(static held => new metal_grid_origin { x = (uint)held.Origin.X, y = (uint)held.Origin.Y }).IfNone(default(metal_grid_origin));

        [Description("Size of the whole picture, 0 where all of it is drawn")]
        internal metal_grid_origin Size => window.Map(static held => new metal_grid_origin { x = (uint)held.Extent.Width, y = (uint)held.Extent.Height }).IfNone(default(metal_grid_origin));

        [Description("Camera of the whole picture that a view shows this window of. One without a size where all of it is drawn")]
        internal shading_camera_view Whole(shading_camera_view seen)
            => window.Map(held => ShadingTypes.shading_camera_part(
                seen, new Vector4(-held.Origin.X, -held.Origin.Y, held.Extent.Width, held.Extent.Height), (uint)held.Extent.Width, (uint)held.Extent.Height)).IfNone(default(shading_camera_view));
    }
}
