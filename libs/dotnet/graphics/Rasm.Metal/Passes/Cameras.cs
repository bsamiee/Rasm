using System.Numerics;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Filters;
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
                   lens = pass.Lens.Map(static held => new Lens { projection = held.View.Parameters(), focus = held.Focus.Parameters() }).IfNone(default(Lens)) with {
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
        => target.Scope.Record(nameof(Planners.imaging_glare_plan), _ => new imaging_glare {
            spread = pass.Cause switch {
                GlareCause.Eye eye => CameraTypes.imaging_glare_in_eye((float)eye.Years, (float)(double.RadiansToDegrees(1d) / eye.DegreesPerPixel)),
                GlareCause.Halo halo => CameraTypes.imaging_glare_halo(new Vector3(halo.Share), new Vector3((float)halo.Reach), (float)halo.Core, halo.Falloff, 1f),
            }, tint = pass.Tint, restraint = (uint)pass.Restraint,
        }, target.Extent, ((uint)imaging_glare_role.picture, target.Destination), [((uint)imaging_glare_role.scene, target.Source)]);

    internal static IO<Unit> Spread(CommandScope scope, (PointSpread Function, PixelExtent Extent) drawn, MPSImage destination)
        => drawn.Function switch {
            PointSpread.Diffraction star => scope.Record(nameof(Planners.imaging_diffraction_plan), _ => new imaging_diffraction {
                iris = star.Pupil.Parameters(), glass = star.Glass.Parameters(), radius = (float)star.Airy, dispersion = star.SpectralSpread, gamut = star.Working.Parameters(),
            }, drawn.Extent, ((uint)imaging_diffraction_role.picture, destination), []),
            PointSpread.Bokeh bokeh => scope.Record(nameof(Planners.imaging_defocus_plan), _ => new imaging_defocus_shot {
                defocus = new imaging_defocus {
                    lens = new Lens { pupil = bokeh.Pupil.Parameters(), glass = bokeh.Glass.Parameters() }, channel_scale = bokeh.Widest is 0f ? Vector4.Zero : bokeh.Radii / bokeh.Widest,
                },
                shapes = new imaging_defocus_shapes { radii = new Vector2(bokeh.Widest), columns = 1, rows = 1 },
            }, drawn.Extent, ((uint)imaging_defocus_role.shapes, destination), []),
        };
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
