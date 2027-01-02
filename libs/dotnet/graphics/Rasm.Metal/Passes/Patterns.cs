using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Patterns {
    internal static Fin<Work> Plan(Picture.Pattern pattern) {
        (PixelExtent whole, UnitRect part) = pattern.Whole.IfNone((pattern.Extent, UnitRect.Unit));
        Vector2 size = whole.Point(Vector2.One) / whole.ShortSide;
        imaging_field_picture picture = new() {
            canvas = new imaging_canvas { extent = size, time = (float)pattern.Seconds, shutter = (float)pattern.Shutter },
            window = new Vector4(part.Low.Vector, part.High.Vector.X - part.Low.Vector.X, part.High.Vector.Y - part.Low.Vector.Y),
            across = pattern.Closed.Across ? WrapMode.Periodic : WrapMode.Clamp, down = pattern.Closed.Down ? WrapMode.Periodic : WrapMode.Clamp,
            holds = field_texel.lanes,
        };
        return Fault.Unless(double.IsFinite(pattern.Seconds) && pattern.Shutter is >= 0d and < double.PositiveInfinity, ImagingReason.Range, (pattern.Seconds, pattern.Shutter))
            .Bind(_ => new FieldGraph(pattern.Field) { Extent = size, Time = picture.canvas.time, Shutter = picture.canvas.shutter }.Lowered())
            .Map(chain => Work.Operation((Picture: picture, Chain: chain), pattern.Extent, static (held, _, _) => Stated(held.Picture, held.Chain)));
    }

    internal static unsafe Fin<Work> Encode(ColorFieldLayer layer, PixelExtent extent)
        => DrawnEffect.Of(
            nameof(Planners.effect_background_points_plan), (effect_background_points_role.picture, effect_background_points_role.followed), BoundRecord.Of(new effect_background_points {
                grain = new effect_background_grain { strength = layer.Grain / (byte.MaxValue * float.Sqrt(12f)), seed = layer.Seed.Hashed },
                mixing = shading_color_mixing.oklab, falloff = layer.Falloff, points = (uint)layer.Points.Count,
            }), new FieldGraph {
                Time = layer.Time, Controls = layer.Streak.Map(static field => FieldPart.Following.Of(static (ref effect_background_points held) => ref held.streak, field.Each)).ToSeq(),
            }, DrawnEffect.Inks([.. layer.Points.Map(static point => point.Light)]), extent,
            static (effect_background_points drawn, nint points, effect_canvas canvas) => new effect_background_points_scene { background = drawn, points = (effect_background_point*)points, canvas = canvas },
            layer.Window, BoundRecord.Stacked(layer.Points.Map(static point => BoundRecord.Of(new effect_background_point { position = point.At }))).Bytes);

    internal static unsafe Work Encode(ReferencePicture reference, PixelExtent extent)
        => Work.Operation(reference, extent, static (held, _, _) => PlannedOperation.Of(nameof(Planners.imaging_rig_picture_plan), pins => new imaging_rig_picture {
            rig = pins.Of<shading_light_rig>(held.Lighting.Parameters(Gamut.StandardRgb, pins)), daylight = pins.Of<shading_light_daylight>(held.Daylight.Parameters()),
        }, imaging_relighting_role.picture));

    internal static Fin<Work> Encode(DensityLayer layer, PixelExtent extent) {
        NoiseTexture look = layer.Settings;
        VortexField vortex = look.VortexShape.IfNone(static () => VortexField.Default with { Radius = ShortSideLength.Create(0f) });
        (double sine, double cosine) = double.SinCos(look.Lighting.Radians);
        imaging_density_picture picture = new() {
            paint = new imaging_density_transfer {
                extinction = new Vector3(look.Extinction.IfNone(-1f)), absorbed = 1f, toward = new Vector3((float)cosine * look.Noise.ScaleX, (float)sine * look.Noise.ScaleY, 0f), shadow = look.Shadow,
                lit = look.Lit, risen = look.Risen, level = look.Level, forward = look.Sun.Map(static sun => sun.Light).IfNone(0f), lean = look.Sun.Map(static sun => sun.Gathering).IfNone(0f),
            },
            cover = 1f,
            matter = new imaging_noise_density {
                noise = look.Noise.At(layer.Time, layer.Seed), bend = look.Bend.At(layer.Time, layer.Seed), time = (float)layer.Time, bend_reach = look.Warp, lean = new Vector2(look.Lean, 0f),
                vortex_radius = vortex.Radius, vortex_twist = (float)vortex.Twist.Revolutions, vortex_tunnel = vortex.Tunnel, vortex_turns = vortex.Turns(layer.Time),
                vortex_arms = (uint)vortex.Arms, contrast = look.Contrast, bank = look.SourceHeight.Share,
                envelope = look.Envelope.Map(static envelope => new Vector3(Vector2.One / new Vector2(envelope.Width, envelope.Height), 0f)).IfNone(Vector3.Zero),
            },
            frame = layer.Frame, sun = layer.Sun.Bind(place => look.Sun.Map(sun => new Vector3(place, sun.Distance))).IfNone(Vector3.Zero),
        };
        return from colors in layer.Encoding.Table(layer.Colors.Samples.AsSpan())
               from glow in layer.Glow.Traverse(ramp => layer.Encoding.Table(ramp.Samples.AsSpan())).As()
               select Work.Operation((Picture: picture, Colors: colors, Glow: glow), extent, static (held, _, _) =>
                   PlannedOperation.Of(nameof(Planners.imaging_density_plan), new imaging_density { picture = held.Picture }, imaging_density_role.shown,
                       [(imaging_density_role.colors, held.Colors), (imaging_density_role.glow, held.Glow)]));
    }

    private static unsafe PlannedOperation Stated(imaging_field_picture picture, FieldChain chain)
        => PlannedOperation.Of(nameof(Planners.imaging_field_plan), pins => picture with { fields = pins.Of(chain.Bytes) }, imaging_field_role.picture,
            chain.Pictures.Map(static (read, index) => (imaging_field_role.followed + (uint)index, new PlannedSource(read))));
}
