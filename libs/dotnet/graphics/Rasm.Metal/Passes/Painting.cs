using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Painting {
    internal static unsafe IO<Unit> Hatch(Target target, ImageFilter.Hatched hatched)
        => (from valid in IO.lift(Fault.Unless(
                hatched.Following is >= 0f and <= 1f && hatched.Toning is >= 0f and <= 1f && hatched.Slack is >= 0f and <= 1f
                    && hatched.Grounds.Count <= int.Min(hatched.Layers.Count, MediaTypes.hatch_most_grounds), ImagingReason.Range, hatched))
            from relief in hatched.Relief.Traverse(held => target.Scope.Image(held.Picture)).As()
            from outlines in hatched.Outlines.Traverse(target.Scope.Image).As()
            from form in hatched.Form.Traverse(target.Scope.Image).As()
            from grounds in hatched.Grounds.MapM(ground =>
                from own in ground.Form.Traverse(target.Scope.Image).As()
                from area in ground.Area.Traverse(target.Scope.Image).As()
                select Seq(own, area)).As()
            from vectors in hatched.Motion.Traverse(motion => target.Scope.Image(motion.Vectors)).As()
            from stream in hatched.Motion.IsSome ? target.Scope.Kept(typeof(ImageFilter.Hatched)).Map(Some) : IO.pure(Option<GraphicsStream>.None)
            from drawn in target.Scope.Record(nameof(Planners.imaging_hatching_plan), pins => new imaging_hatching_work {
                hatching = new Hatching {
                    ink = hatched.Ink, paper = hatched.Paper, luminance = hatched.Working.Luminance, hand = (float)hatched.Hand.Radians, following = hatched.Following, toning = hatched.Toning,
                    bend = hatched.Relief.Map(static held => held.Bend).IfNone(0f), relief = hatched.Relief.Map(static held => held.Kind).IfNone(Hatch_relief.none), seed = hatched.Seed,
                },
                layers = pins.Of<Hatch_layer>(hatched.Layers.ToArray()), layer_count = (uint)hatched.Layers.Count,
                structure = new imaging_structure { deviation = (float)hatched.Smoothing, faint = MediaTypes.imaging_structure_faint },
                slack = hatched.Slack, interval = hatched.Motion.Map(static motion => motion.Seconds).IfNone(0f), motion = hatched.Motion.Map(static motion => motion.Field).IfNone(default(motion_field)),
            }, target.Extent, ((uint)imaging_hatching_role.drawing, target.Destination), [
                ((uint)imaging_hatching_role.picture, Some(target.Source)), ((uint)imaging_hatching_role.relief, relief), ((uint)imaging_hatching_role.outlines, outlines),
                ((uint)imaging_hatching_role.motion, vectors), ((uint)imaging_hatching_role.form, form),
                .. grounds.Flatten().Map(static (ground, index) => ((uint)imaging_hatching_role.grounds + (uint)index, ground)),
            ], stream)
            select drawn).Bracket();

    internal static IO<Unit> Flatten(Target target, ImageFilter.Flattened flattened)
        => (from radii in flattened.Radii.Traverse(target.Scope.Image).As()
            from regions in flattened.Regions.Traverse(target.Held).As()
            from form in flattened.Form.Traverse(target.Scope.Image).As()
            from drawn in target.Scope.Record(nameof(Planners.imaging_kuwahara_plan), _ => flattened.Brush.Parameters(labeled: Labeled(regions)), target.Extent,
                ((uint)imaging_kuwahara_role.finished, target.Destination), [
                    ((uint)imaging_kuwahara_role.picture, Some(target.Source)), ((uint)imaging_kuwahara_role.radii, radii),
                    ((uint)imaging_kuwahara_role.form, form),
                ], textures: [((uint)imaging_kuwahara_role.regions, regions)])
            select drawn).Bracket();

    internal static IO<Unit> Stipple(Target target, ImageFilter.Stippled stippled)
        => (from form in stippled.Form.Traverse(target.Scope.Image).As()
            from stamp in stippled.Stamp.Traverse(target.Scope.Image).As()
            from stream in stippled.Dots.Following ? target.Scope.Kept(typeof(ImageFilter.Stippled)).Map(Some) : IO.pure(Option<GraphicsStream>.None)
            from drawn in target.Scope.Record(nameof(Planners.imaging_stipple_plan), _ => stippled.Dots.Parameters(working: stippled.Working, luminance: stippled.Working.Luminance), target.Extent,
                ((uint)imaging_stipple_role.finished, target.Destination), [
                    ((uint)imaging_stipple_role.picture, Some(target.Source)), ((uint)imaging_stipple_role.form, form), ((uint)imaging_stipple_role.stamp, stamp),
                ], stream)
            select drawn).Bracket();

    private static uint Labeled(Option<IMTLTexture> regions) => regions.Exists(static texture => texture.PixelFormat is MTLPixelFormat.R32Uint).Flag;

    internal static unsafe IO<Unit> Paint(Target target, ImageFilter.Painted painted) {
        PaintedSheet work = painted.Work;
        return (from relief in painted.Relief.Traverse(target.Scope.Image).As()
                from regions in painted.Regions.Traverse(target.Held).As()
                from form in painted.Form.Traverse(target.Scope.Image).As()
                from air in painted.Air.Traverse(target.Scope.Image).As()
                from strokes in painted.Strokes.MapM(stroke =>
                    from deposit in target.Read(stroke.Deposit)
                    from contact in stroke.Contact.Traverse(target.Read).As()
                    select Seq(Some(deposit), contact)).As()
                from drawn in target.Scope.Record(nameof(Planners.imaging_paint_plan), pins => new imaging_paint_work {
                    palette = work.Palette.Parameters(working: Gamut.StandardRgb), sheet = work.Sheet.Parameters(working: Gamut.StandardRgb, pixel: (float)(work.Width.Meters / target.Extent.Width)),
                    water = work.Water.Parameters(), light = work.Light.Parameters(),
                    steps = pins.Of<imaging_paint_step>(work.Steps.Map(static step => step.Parameters()).ToArray()), step_count = (uint)work.Steps.Count, labeled = Labeled(regions),
                }, target.Extent, ((uint)imaging_paint_role.shown, target.Destination), [
                    ((uint)imaging_paint_role.picture, Some(target.Source)), ((uint)imaging_paint_role.relief, relief),
                    ((uint)imaging_paint_role.form, form), ((uint)imaging_paint_role.air, air),
                    .. strokes.Flatten().Map(static (plane, index) => ((uint)imaging_paint_role.drawings + (uint)index, plane)),
                ], textures: [((uint)imaging_paint_role.regions, regions)])
                select drawn).Bracket();
    }
}
