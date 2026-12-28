using System.ComponentModel;
using System.Numerics;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Patterns {
    [Description("A field over a picture, averaged over each of its pixels")]
    internal static Fin<Work> Plan(Picture.Pattern pattern) {
        (PixelExtent whole, UnitRect part) = pattern.Whole.IfNone((pattern.Extent, UnitRect.Unit));
        Vector2 size = whole.Point(Vector2.One) / whole.ShortSide;
        imaging_field_picture picture = new() {
            canvas = new imaging_canvas { extent = size, time = (float)pattern.Seconds, shutter = (float)pattern.Shutter },
            window = new Vector4(part.Low.Vector, part.High.Vector.X - part.Low.Vector.X, part.High.Vector.Y - part.Low.Vector.Y),
            across = pattern.Closed.Across ? metal_wrap_mode_code.periodic : metal_wrap_mode_code.clamp, down = pattern.Closed.Down ? metal_wrap_mode_code.periodic : metal_wrap_mode_code.clamp,
            holds = field_texel.lanes,
        };
        return Fault.Unless(double.IsFinite(pattern.Seconds) && pattern.Shutter is >= 0d and < double.PositiveInfinity, ImagingReason.Range, (pattern.Seconds, pattern.Shutter))
            .Bind(_ => new FieldGraph(pattern.Field) { Extent = size, Time = picture.canvas.time, Shutter = picture.canvas.shutter }.Lowered())
            .Map(chain => Work.Draw((Picture: picture, Chain: chain), pattern.Extent, Drawn));
    }

    [Description("Colors that run together from points, by the effect layers take")]
    internal static Fin<Work> Encode(ProceduralField.ColorFieldLayer layer, PixelExtent extent)
        => from counted in Fault.Unless(layer.Points.Count <= InternalMetalTypes.effect_background_most_points, ImagingReason.Miscounted, layer.Points.Count)
           from drawn in DrawnEffect.Of(ShaderFunction.EffectBackgroundPoints, ShaderFunction.EffectBackgroundPointsVaried, _ => new effect_background_points {
               grain = new effect_background_grain { strength = layer.Grain / (byte.MaxValue * float.Sqrt(12f)), seed = layer.Seed.Hashed },
               mixing = effect_background_mixing.oklab, falloff = layer.Falloff, points = (uint)layer.Points.Count,
           }, new FieldGraph(), DrawnEffect.Inks([.. layer.Points.Map(static point => point.Light)]), layer.Window.Map(held => (extent, held.Extent, held.Origin)),
               [BoundRecord.Stacked(layer.Points.Map(static point => BoundRecord.Of<effect_background_point, KernelSource>(new effect_background_point { position = point.At })))])
           select (Work)new Work.Kernel(drawn, [new Picture.Filtered(KernelRecord.Clear.Opaque, new ImageFilter.Scale(extent, Resampling.Linear))]);

    internal static Work Encode(ProceduralField.NoiseMask mask, PixelExtent extent)
        => Work.Draw(mask, extent, static (scope, held, destination) => scope.Record(nameof(Planners.imaging_noise_mask_plan), _ => new imaging_noise_mask {
            domain = held.Domain, frames = (uint)held.Frames, seed = held.Seed, spread = held.Deviation, persistence = held.Persistence,
        }, (imaging_noise_mask_role.mask, destination)));

    [Description("A lit setup, whose lamps stand in a table beside its record")]
    internal static Fin<Work> Encode(ProceduralField.ReferencePicture reference) {
        using PinnedMemory pins = new();
        KernelRecord lit = KernelRecord.Of(reference.Lighting.Parameters(Gamut.StandardRgb, pins) with { highlights = default }).Called(ShaderFunction.ImagingReferencePicture);
        return Picture.Table([.. reference.Lighting.Highlights.Bind(static lamp => Seq(
            new Vector4(lamp.CenterAcross, lamp.CenterUp, lamp.Sharpness, lamp.Intensity), new Vector4(lamp.Gel.Light, 0f))), Vector4.Zero]).Map(Work (table) => new Work.Kernel(lit, [table]));
    }

    internal static Work Encode(ProceduralField.DensityLayer layer, PixelExtent extent) {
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
                noise = look.Noise.At(layer.Time, layer.Seed), bend = look.Bend.At(layer.Time, layer.Seed), bend_reach = look.Warp, lean = new Vector2(look.Lean, 0f),
                vortex_radius = vortex.Radius, vortex_twist = (float)vortex.Twist.Revolutions, vortex_tunnel = vortex.Tunnel, vortex_turns = vortex.Turns(layer.Time),
                vortex_arms = (uint)vortex.Arms, contrast = look.Contrast, bank = look.SourceHeight.Share,
                envelope = look.Envelope.Map(static envelope => new Vector3(Vector2.One / new Vector2(envelope.Width, envelope.Height), 0f)).IfNone(Vector3.Zero),
            },
            frame = layer.Frame, sun = layer.Sun.Bind(place => look.Sun.Map(sun => new Vector3(place, sun.Distance))).IfNone(Vector3.Zero),
        };
        return Work.Draw((
            Picture: picture, Colors: ColorKernels.Table(layer.Colors.Samples.AsSpan(), layer.Encoding.Transfer),
            Glow: layer.Glow.Map(ramp => ColorKernels.Table(ramp.Samples.AsSpan(), layer.Encoding.Transfer))), extent, static (scope, held, shown) =>
                scope.Record(nameof(Planners.imaging_density_plan), _ => new imaging_density { picture = held.Picture }, (imaging_density_role.shown, shown),
                    [(imaging_density_role.colors, held.Colors), (imaging_density_role.glow, held.Glow)]));
    }

    private static unsafe IO<Unit> Drawn(CommandScope scope, (imaging_field_picture Picture, FieldChain<Picture> Chain) held, MPSImage destination)
        => scope.Record(nameof(Planners.imaging_field_plan), pins => held.Picture with { fields = pins.Of(held.Chain.Bytes) }, (imaging_field_role.picture, destination),
            held.Chain.Pictures.Map(static (picture, index) => (imaging_field_role.followed + (uint)index, new PlannedSource(picture))));
}
