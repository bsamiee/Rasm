using System.Numerics;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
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

    internal static IO<Unit> Selected(Target target, ImageFilter.BrightPass pass)
        => target.Scope.Record(nameof(Planners.imaging_glare_plan), _ => new imaging_glare { threshold = pass.Threshold, knee = pass.Knee, tint = Vector3.One },
            target.Extent, ((uint)imaging_glare_role.source, target.Destination), [((uint)imaging_glare_role.scene, target.Source)]);

    internal static IO<Unit> Spread(CommandScope scope, (PointSpread Function, PixelExtent Extent) drawn, MPSImage destination)
        => drawn.Function switch {
            PointSpread.Diffraction star => scope.Record(nameof(Planners.imaging_diffraction_plan), _ => new imaging_diffraction {
                iris = star.Pupil.Parameters(), glass = star.Glass.Parameters(), radius = (float)star.Airy, dispersion = star.SpectralSpread, gamut = star.Working.Parameters(),
                bands = star.Bands, bandwidth = star.Bandwidth, samples = (uint)star.Samples,
            }, drawn.Extent, ((uint)imaging_diffraction_role.picture, destination), []),
            PointSpread.Bokeh bokeh => scope.Record(nameof(Planners.imaging_defocus_plan), _ => new imaging_defocus_shot {
                defocus = new imaging_defocus {
                    lens = new Lens { pupil = bokeh.Pupil.Parameters(), glass = bokeh.Glass.Parameters() }, channel_scale = bokeh.Widest is 0f ? Vector4.Zero : bokeh.Radii / bokeh.Widest,
                },
                shapes = new imaging_defocus_shapes { radii = new Vector2(bokeh.Widest), columns = 1, rows = 1 },
            }, drawn.Extent, ((uint)imaging_defocus_role.shapes, destination), []),
        };
}

internal static unsafe class Flares {
    internal static IO<Unit> Drawn(CommandScope scope, (ProceduralField.Flare Flare, PixelExtent Extent) held, MPSImage destination) {
        ProceduralField.Flare flare = held.Flare;
        float pixel = 1f / held.Extent.ShortSide;
        Seq<(RampTable Colors, imaging_flare_element Element)> drawn = Seq(
            Lit(flare.Hotspot, new() { shape = imaging_flare_shape.glow, copies = 1u, first = 1f, last = 1f, size = flare.HotspotSize, softness = pixel * flare.HotspotBand }),
            Lit(flare.Starburst, new() {
                shape = imaging_flare_shape.star, copies = 1u, first = 1f, last = 1f, size = flare.StarburstLength, falloff = 2f, rays = flare.StarburstDensity,
                sharpness = flare.StarburstSharpness, shimmer = flare.Shimmer, seed = flare.Field.Parameters(),
            }),
            Lit(flare.Bar, new() {
                shape = imaging_flare_shape.streak, copies = 1u, first = 1f, last = 1f, size = flare.BarLength, width = pixel * flare.BarThickness, falloff = flare.BarFalloff,
                turn = (float)flare.BarAngle.Radians,
            }),
            Lit(flare.Ring, new() {
                shape = imaging_flare_shape.ring, copies = 1u, first = flare.RingMagnification, last = flare.RingMagnification, size = flare.RingRadius, width = flare.RingWidth,
                softness = pixel * flare.RingBand,
            }),
            Lit(flare.Ghosts, new() {
                shape = imaging_flare_shape.opening, copies = (uint)flare.GhostCount, first = flare.GhostFirst, last = flare.GhostLast, spacing = flare.GhostSpacing,
                variation = flare.GhostVariation, size = pixel * flare.GhostSize, softness = pixel * flare.GhostSize * flare.GhostSoftness, seed = flare.Draws.Parameters(),
            })).Choose(identity).Strict();
        imaging_flare_element[] elements = [.. drawn.Zip(drawn.Scan(0u, static (first, row) => first + (uint)row.Colors.Samples.Length)).Map(static row => row.First.Element with {
            colors = new imaging_flare_ramp { first = row.Second, count = (uint)row.First.Colors.Samples.Length, offset = row.First.Colors.Offset },
        })];
        imaging_flare_color[] colors = [.. drawn.Bind(static row => toSeq(row.Colors.Samples)).Map(static light => new imaging_flare_color { light = light })];
        imaging_lamp lamp = new() {
            anchor = Anchored(flare.Anchor), light = Vector3.One, radius = flare.OcclusionRadius.Map(static radius => (float)radius).IfNone(flare.HotspotSize),
        };
        return from depth in flare.Occluders.Traverse(scope.Image).As()
               from lit in scope.Record(nameof(Planners.imaging_flare_plan), pins => new imaging_flare_scene {
                   flare = new imaging_flare {
                       lens = new Lens { pupil = new Lens_pupil { iris = flare.Aperture.Parameters(), axial_color = flare.Fringe, spherical = -0.2f, barrel = 0.35f } },
                       dust = flare.Streaks.Parameters(), reflected = 1f,
                   },
                   lamps = new imaging_lamp_rows { first = pins.Of<imaging_lamp>(new[] { lamp }), count = 1u },
                   elements = new imaging_flare_element_rows { first = pins.Of<imaging_flare_element>(elements), count = (uint)elements.Length },
                   colors = new imaging_flare_color_rows { first = pins.Of<imaging_flare_color>(colors), count = (uint)colors.Length },
               }, held.Extent, ((uint)imaging_flare_role.light, destination), [((uint)imaging_flare_role.depth, depth)])
               select lit;

        static Option<(RampTable Colors, imaging_flare_element Element)> Lit(Option<(RampTable Colors, float Stops)> band, imaging_flare_element element)
            => band.Map(held => (held.Colors, element with { light = new Vector3(float.Exp2(held.Stops)), spacing = element.spacing is 0f ? 1f : element.spacing }));
    }

    internal static IO<Unit> Marched(CommandScope scope, (ProceduralField.Rays Rays, PixelExtent Extent) held, MPSImage destination)
        => from light in scope.Image(held.Rays.Light)
           from depth in held.Rays.Occluders.Traverse(scope.Image).As()
           let shafts = new imaging_shafts {
               lamp = new imaging_lamp { anchor = Anchored(held.Rays.Anchor), light = held.Rays.Strength * held.Rays.Encoding.Gamut.Linear(held.Rays.Tint).AsVector3() },
               reach = held.Rays.Reach / held.Extent.ShortSide, density = 1f, falloff = held.Rays.Falloff, jitter = held.Rays.Jitter, samples = (uint)held.Rays.Samples, seed = held.Rays.Seed.Parameters(),
           }
           from gathered in scope.Record(nameof(Planners.imaging_flare_plan), pins => new imaging_flare_scene { shafts = pins.Of<imaging_shafts>(new[] { shafts }) },
               held.Extent, ((uint)imaging_flare_role.light, destination), [((uint)imaging_flare_role.source, Some(light)), ((uint)imaging_flare_role.depth, depth)])
           select gathered;

    internal static IO<Unit> Imaged(Target target, ImageFilter.Ghosts pass)
        => target.Scope.Record(nameof(Planners.imaging_flare_plan), pins => new imaging_flare_scene {
            ghosts = pins.Of<imaging_ghost_copies>(new[] {
                new imaging_ghost_copies { count = (uint)pass.Count, sizes = pass.Sizes, softness = pass.Softness, modulation = pass.Modulation, shift = pass.Shift },
            }),
        }, target.Extent, ((uint)imaging_flare_role.light, target.Destination), [((uint)imaging_flare_role.source, target.Source)]);

    private static Anchor_parameters Anchored(LightAnchor anchor)
        => anchor switch {
            LightAnchor.Screen screen => new Anchor_parameters { position = screen.Position },
            LightAnchor.Projected projected => new Anchor_parameters { camera = projected.Camera.Parameters(), target = projected.Target, projected = 1u },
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
