using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Painting {
    extension(FormLead lead) {
        internal Seq<(imaging_guide Kind, PlannedSource Source)> Guides
            => [(imaging_guide.outlines, lead.Outlines), (imaging_guide.motion, lead.Motion.Map(static motion => motion.Vectors)), (imaging_guide.form, lead.Form)];

        internal (float Seconds, motion_field Field) Moved => lead.Motion.Map(static motion => (motion.Seconds, motion.Field)).IfNone((0f, default(motion_field)));
    }

    internal static unsafe IO<Unit> Hatch(Target target, ImageFilter.Hatched hatched)
        => from valid in IO.lift(Fault.Unless(
               hatched.Following is >= 0f and <= 1f && hatched.Toning is >= 0f and <= 1f && hatched.Slack is >= 0f and <= 1f
                   && hatched.Grounds.Count <= hatched.Layers.Count, ImagingReason.Range, hatched))
           from drawn in target.Scope.Record(nameof(Planners.imaging_hatching_plan), pins => new imaging_hatching_work {
               hatching = new Hatching {
                   ink = hatched.Ink, paper = hatched.Paper, luminance = hatched.Working.Luminance, toning = hatched.Toning,
                   bend = hatched.Relief.Map(static held => held.Bend).IfNone(0f), relief = hatched.Relief.Map(static held => held.Kind).IfNone(Hatch_relief.none), seed = hatched.Seed,
                   course = new imaging_course {
                       hand = (float)hatched.Hand.Radians, following = hatched.Following, smoothing = (float)hatched.Smoothing / target.Extent.ShortSide, faint = MediaTypes.imaging_structure_faint,
                       contrast = hatched.Contrast, slack = hatched.Slack, interval = hatched.Lead.Moved.Seconds, motion = hatched.Lead.Moved.Field,
                   },
               },
               layers = pins.Of<Hatch_layer>(hatched.Layers.ToArray()), layer_count = (uint)hatched.Layers.Count,
           }, (imaging_hatching_role.drawing, target.Destination), [
               (imaging_hatching_role.picture, target.Source), (imaging_hatching_role.relief, hatched.Relief.Map(static held => held.Picture)),
               .. hatched.Lead.Guides.Map(static guide => (imaging_hatching_role.guides + (uint)guide.Kind, guide.Source)),
               .. hatched.Grounds.Bind(static ground => Seq(ground.Form, ground.Area)).Map(static (ground, index) => (imaging_hatching_role.grounds + (uint)index, new PlannedSource(ground))),
           ], keeps: hatched.Lead.Motion.IsSome)
           select drawn;

    internal static IO<Unit> Flatten(Target target, ImageFilter.Flattened flattened)
        => from regions in flattened.Regions.Traverse(target.Scope.Texture).As()
           from drawn in target.Scope.Record(nameof(Planners.imaging_kuwahara_plan), _ => flattened.Brush.Parameters(), (imaging_kuwahara_role.finished, target.Destination), [
               (imaging_kuwahara_role.picture, target.Source), (imaging_kuwahara_role.radii, flattened.Radii), (imaging_kuwahara_role.form, flattened.Form), (Labeled(regions) ? imaging_kuwahara_role.labels : imaging_kuwahara_role.numbers, regions),
           ])
           select drawn;

    internal static IO<Unit> Stipple(Target target, ImageFilter.Stippled stippled)
        => target.Scope.Record(nameof(Planners.imaging_stipple_plan), _ => Stated(stippled), (stippled.Places ? imaging_stipple_role.sites : imaging_stipple_role.finished, target.Destination), [
            (imaging_stipple_role.picture, target.Source), (imaging_stipple_role.form, stippled.Lead.Form), (imaging_stipple_role.stamp, stippled.Stamp),
            (imaging_stipple_role.motion, stippled.Lead.Motion.Map(static motion => motion.Vectors)), (imaging_stipple_role.start, stippled.Start),
        ], Some(target.Extent), keeps: stippled.Lead.Motion.IsSome);

    [Description("Size of the picture that holds a texel for each dot")]
    internal static Fin<PixelExtent> Dots(ImageFilter.Stippled stippled, PixelExtent picture)
        => PlannedOperation.Asked(nameof(Planners.imaging_stipple_plan), _ => Stated(stippled), picture, imaging_stipple_role.sites, imaging_stipple_role.picture).Made;

    private static imaging_stipple Stated(ImageFilter.Stippled stippled)
        => stippled.Dots.Parameters(working: stippled.Working, luminance: stippled.Working.Luminance, interval: stippled.Lead.Moved.Seconds, motion: stippled.Lead.Moved.Field);

    private static bool Labeled(Option<IMTLTexture> regions) => regions.Exists(static texture => texture.PixelFormat is MTLPixelFormat.R32Uint);

    internal static unsafe IO<Unit> Paint(Target target, ImageFilter.Painted painted) {
        PaintedSheet work = painted.Work;
        return from regions in painted.Regions.Traverse(target.Scope.Texture).As()
               from drawn in target.Scope.Record(nameof(Planners.imaging_paint_plan), pins => new imaging_paint_work {
                   sheet = work.Sheet.Parameters(working: Gamut.StandardRgb, pixel: (float)(work.Width.Meters / target.Extent.Width)), light = work.Light.Parameters(),
                   interval = painted.Lead.Moved.Seconds, motion = painted.Lead.Moved.Field,
                   media = pins.Of<imaging_paint_medium>(work.Media.Map(static medium => medium.Parameters(working: Gamut.StandardRgb)).ToArray()), medium_count = (uint)work.Media.Count,
                   steps = pins.Of<imaging_paint_step>(work.Steps.Map(static step => step.Parameters()).ToArray()), step_count = (uint)work.Steps.Count,
               }, (painted.Surface ? imaging_paint_role.surface : imaging_paint_role.shown, target.Destination), [
                   (imaging_paint_role.picture, target.Source), (imaging_paint_role.relief, painted.Relief), (Labeled(regions) ? imaging_paint_role.labels : imaging_paint_role.numbers, regions), (imaging_paint_role.form, painted.Lead.Form),
                   (imaging_paint_role.outlines, painted.Lead.Outlines), (imaging_paint_role.motion, painted.Lead.Motion.Map(static motion => motion.Vectors)), (imaging_paint_role.air, painted.Air),
                   .. painted.Strokes.Bind(static stroke => Seq(Some(stroke.Deposit), stroke.Contact)).Map(static (plane, index) => (imaging_paint_role.drawings + (uint)index, new PlannedSource(plane))),
               ], keeps: painted.Lead.Motion.IsSome)
               select drawn;
    }
}
