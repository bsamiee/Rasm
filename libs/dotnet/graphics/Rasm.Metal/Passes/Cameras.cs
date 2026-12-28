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
        => from depth in pass.Depth.Traverse(target.Scope.Image).As()
           from radii in pass.Radii.Traverse(target.Scope.Image).As()
           from share in pass.Share.Traverse(target.Scope.Image).As()
           from behind in pass.Behind.Traverse(target.Scope.Image).As()
           let radius = (float)(pass.Radius / target.Extent.Height)
           from blurred in target.Scope.Record(nameof(Planners.imaging_defocus_plan), _ => new imaging_defocus_shot {
               defocus = new imaging_defocus {
                   lens = pass.Lens.Map(static held => new Rasm.Imaging.Shading.Lens { projection = held.View.Parameters(), focus = held.Focus.Parameters() }).IfNone(default(Rasm.Imaging.Shading.Lens)) with {
                       pupil = pass.Pupil.Parameters(),
                       glass = pass.Glass.Parameters(),
                   },
                   zone = new Vector2((float)pass.Zone.Before.Meters, (float)pass.Zone.Behind.Meters), strength = pass.Strength,
                   channel_scale = pass.ChannelScale, radius = radius, limit = float.Min(float.Abs(radius), 1f), highlights = pass.Highlights,
                   detail = pass.Detail, highlight_detail = pass.HighlightDetail, border = pass.Border.Code,
               },
           }, target.Extent, ((uint)imaging_defocus_role.picture, target.Destination), [
               ((uint)imaging_defocus_role.scene, target.Source), ((uint)imaging_defocus_role.depth, depth), ((uint)imaging_defocus_role.radius, radii),
               ((uint)imaging_defocus_role.share, share), ((uint)imaging_defocus_role.behind, behind),
           ])
           select blurred;

    internal static IO<Unit> Glared(Target target, ImageFilter.Glare pass)
        => from coverage in pass.From.Traverse(target.Scope.Image).As()
           from distance in pass.Distance.Traverse(target.Scope.Image).As()
           from soil in pass.Soil.Traverse(target.Scope.Image).As()
           from spread in target.Scope.Record(nameof(Planners.imaging_glare_plan), pins => Gained(pass.Scene.Parameters(
               glare_spread: default(imaging_glare_spread), glare_radian: (float)pass.Radian, glare_stored: default(shading_color_encoding), glare_destination: default(shading_color_encoding),
               working: pass.Working, pins: pins), float.Exp2(pass.Scene.Highlights)), target.Extent, ((uint)imaging_glare_role.picture, target.Destination), [
               ((uint)imaging_glare_role.scene, Some(target.Source)), ((uint)imaging_glare_role.coverage, coverage), ((uint)imaging_glare_role.distance, distance),
               ((uint)imaging_glare_role.dirt, soil),
           ])
           select spread;

    private static imaging_glare_scene Gained(imaging_glare_scene scene, float gain) => scene with { glare = scene.glare with { tint = gain * scene.glare.tint } };

    internal static IO<Unit> Selected(Target target, ImageFilter.BrightPass pass)
        => from coverage in pass.From.Traverse(target.Scope.Image).As()
           from selected in target.Scope.Record(nameof(Planners.imaging_glare_plan), _ => new imaging_glare_scene {
               glare = new imaging_glare { threshold = pass.Threshold, knee = pass.Knee, tint = Vector3.One, opacity = 1f },
           }, target.Extent, ((uint)imaging_glare_role.source, target.Destination), [((uint)imaging_glare_role.scene, Some(target.Source)), ((uint)imaging_glare_role.coverage, coverage)])
           select selected;

    internal static IO<Unit> Spread(CommandScope scope, (PointSpread Function, PixelExtent Extent) drawn, MPSImage destination)
        => drawn.Function switch {
            PointSpread.Diffraction star => scope.Record(nameof(Planners.imaging_diffraction_plan), _ => new imaging_diffraction {
                iris = star.Pupil.Parameters(), glass = star.Glass.Parameters(), radius = (float)star.Airy, dispersion = star.SpectralSpread, gamut = star.Working.Parameters(),
                bands = star.Bands, bandwidth = star.Bandwidth, samples = (uint)star.Samples,
            }, drawn.Extent, ((uint)imaging_diffraction_role.picture, destination), []),
            PointSpread.Bokeh bokeh => scope.Record(nameof(Planners.imaging_defocus_plan), _ => new imaging_defocus_shot {
                defocus = new imaging_defocus {
                    lens = new Rasm.Imaging.Shading.Lens { pupil = bokeh.Pupil.Parameters(), glass = bokeh.Glass.Parameters() }, channel_scale = bokeh.Widest is 0f ? Vector4.Zero : bokeh.Radii / bokeh.Widest,
                },
                shapes = new imaging_defocus_shapes { radii = new Vector2(bokeh.Widest), columns = 1, rows = 1 },
            }, drawn.Extent, ((uint)imaging_defocus_role.shapes, destination), []),
        };
}

internal static unsafe class Flares {
    internal static IO<Unit> Drawn(CommandScope scope, ProceduralField.Flare flare, MPSImage destination) {
        shading_camera_pose camera = flare.Camera.Map(static held => held.Parameters()).IfNone(default(shading_camera_pose));
        imaging_lamp[] lamps = [.. flare.Lamps.Map(lamp => {
            Anchor_parameters seen = new() { camera = camera, flags = lamp.Foremost ? imaging_anchor_flags.foremost : imaging_anchor_flags.none };
            return lamp.Lamp.Parameters(anchor: lamp.Place.Match(
                Left: pixel => seen with { position = pixel }, Right: target => seen with { target = target, flags = seen.flags | imaging_anchor_flags.target }));
        })];
        return from size in IO.lift(destination.Dimensions)
               from scene in flare.Scene.Traverse(scope.Image).As()
               from source in flare.Source.Traverse(scope.Image).As()
               from depth in flare.Depth.Traverse(scope.Image).As()
               from opening in flare.Opening.Traverse(scope.Image).As()
               from before in flare.Before.Traverse(scope.Image).As()
               from drawn in scope.Record(nameof(Planners.imaging_flare_plan), pins => Stated(flare, camera.lens, lamps, pins), size, ((uint)imaging_flare_role.light, destination), [
                   ((uint)imaging_flare_role.scene, scene), ((uint)imaging_flare_role.source, source), ((uint)imaging_flare_role.depth, depth),
                   ((uint)imaging_flare_role.aperture, opening), ((uint)imaging_flare_role.before, before),
               ])
               select drawn;
    }

    private static imaging_flare_scene Stated(ProceduralField.Flare flare, shading_camera_lens view, imaging_lamp[] lamps, PinnedMemory pins) {
        FlareScene settings = flare.Settings;
        imaging_flare_scene scene = settings.Parameters(
            flare_lens_projection: view, flare_lens_pupil_iris_circumradius: settings.Flare.Lens.Pupil.Iris.Circumradius,
            flare_lens_glass_seed: new HashSeed(settings.Flare.Lens.Glass.Seed, 0u, 0u).Parameters(), flare_seconds: flare.Seconds, flare_elements: (uint)settings.Elements.Count,
            lamps: settings.Elements.IsEmpty && settings.Glass.Faces.IsEmpty ? default(imaging_lamp_rows)
                : new imaging_lamp_rows { first = pins.Of<imaging_lamp>(lamps), count = (uint)lamps.Length },
            pins: pins, working: flare.Working, shafts_lamp: lamps.FirstOrDefault(), shafts_seed: flare.Draw.Parameters());
        return lamps is [] ? scene with { shafts = default(imaging_shafts) } : scene;
    }
}

internal static class Sensors {
    internal static IO<Unit> Captured(Target target, ImageFilter.Captured pass)
        => from infrared in pass.Infrared.Traverse(target.Scope.Image).As()
           from lamp in pass.Lamp.Traverse(target.Scope.Image).As()
           from exposed in target.Scope.Record(nameof(Planners.imaging_sensor_plan),
               _ => pass.Camera.Parameters(working: pass.Working, seed: pass.Frame.Parameters(),
                   origin: pass.Window.Map(static held => new metal_grid_origin { x = (uint)held.Origin.X, y = (uint)held.Origin.Y }).IfNone(default(metal_grid_origin)),
                   whole: pass.Window.Map(static held => new metal_grid_origin { x = (uint)held.Extent.Width, y = (uint)held.Extent.Height }).IfNone(default(metal_grid_origin))), target.Extent,
               ((uint)imaging_sensor_role.picture, target.Destination), [
                   ((uint)imaging_sensor_role.scene, target.Source), ((uint)imaging_sensor_role.infrared, infrared), ((uint)imaging_sensor_role.lamp, lamp),
               ])
           select exposed;
}
