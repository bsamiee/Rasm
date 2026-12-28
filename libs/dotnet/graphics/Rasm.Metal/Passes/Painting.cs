using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Painting {
    extension(FormLead lead) {
        internal Seq<(imaging_guide Kind, PlannedSource Source)> Guides
            => [(imaging_guide.outlines, lead.Outlines), (imaging_guide.motion, lead.Motion.Map(static motion => motion.Vectors)), (imaging_guide.form, lead.Form)];

        internal (float Seconds, shading_motion_field Field) Moved => lead.Motion.Map(static motion => (motion.Seconds, motion.Field)).IfNone((0f, default(shading_motion_field)));
    }

    internal static Fin<PlannedOperation> Stated(HatchFilter hatched, Picture input, PixelExtent size)
        => Fault.Unless(hatched.Following is >= 0f and <= 1f && hatched.Toning is >= 0f and <= 1f && hatched.Slack is >= 0f and <= 1f
                && hatched.Grounds.Count <= hatched.Layers.Count, ImagingReason.Range, hatched)
            .Map(_ => PlannedOperation.Of(nameof(Planners.imaging_hatching_plan), pins => Rows(hatched, size, pins), imaging_hatching_role.drawing, [
                (imaging_hatching_role.picture, input), (imaging_hatching_role.relief, hatched.Relief.Map(static held => held.Picture)),
                .. hatched.Lead.Guides.Map(static guide => (imaging_hatching_role.guides + (uint)guide.Kind, guide.Source)),
                .. hatched.Grounds.Bind(static ground => Seq(ground.Form, ground.Area)).Map(static (ground, index) => (imaging_hatching_role.grounds + (uint)index, new PlannedSource(ground))),
            ]).Following(hatched.Lead.Motion.IsSome));

    private static unsafe imaging_hatching_work Rows(HatchFilter hatched, PixelExtent size, PinnedMemory pins)
        => new() {
            hatching = new imaging_hatching {
                ink = hatched.Ink, paper = hatched.Paper, luminance = hatched.Working.Luminance, toning = hatched.Toning,
                bend = hatched.Relief.Map(static held => held.Bend).IfNone(0f), relief = hatched.Relief.Map(static held => held.Kind).IfNone(HatchRelief.None), seed = hatched.Seed,
                course = new imaging_course {
                    hand = (float)hatched.Hand.Radians, following = hatched.Following, smoothing = (float)hatched.Smoothing / size.ShortSide, faint = MediaTypes.imaging_structure_faint,
                    contrast = hatched.Contrast, slack = hatched.Slack, interval = hatched.Lead.Moved.Seconds, motion = hatched.Lead.Moved.Field,
                },
            },
            layers = pins.Of<imaging_hatch_layer>(hatched.Layers.Map(static layer => layer.Parameters()).ToArray()), layer_count = (uint)hatched.Layers.Count,
        };

    internal static Fin<PlannedOperation> Stated(KuwaharaFilter flattened, Picture input, Func<Picture, Fin<IMTLTexture>> textures)
        => Labeled(flattened.Regions, textures).Map(labeled => PlannedOperation.Of(nameof(Planners.imaging_kuwahara_plan), flattened.Brush.Parameters(), imaging_kuwahara_role.finished, [
            (imaging_kuwahara_role.picture, input), (imaging_kuwahara_role.radii, flattened.Radii), (imaging_kuwahara_role.form, flattened.Form),
            (labeled ? imaging_kuwahara_role.labels : imaging_kuwahara_role.numbers, flattened.Regions),
        ]));

    internal static PlannedOperation Stated(StippleFilter stippled, Picture input)
        => PlannedOperation.Of(nameof(Planners.imaging_stipple_plan),
            stippled.Dots.Parameters(working: stippled.Working, luminance: stippled.Working.Luminance, interval: stippled.Lead.Moved.Seconds, motion: stippled.Lead.Moved.Field),
            stippled.Places ? imaging_stipple_role.sites : imaging_stipple_role.finished, [
                (imaging_stipple_role.picture, input), (imaging_stipple_role.form, stippled.Lead.Form), (imaging_stipple_role.stamp, stippled.Stamp),
                (imaging_stipple_role.motion, stippled.Lead.Motion.Map(static motion => motion.Vectors)), (imaging_stipple_role.start, stippled.Start),
            ]).Following(stippled.Lead.Motion.IsSome) with { Resizes = stippled.Places };

    private static Fin<bool> Labeled(Option<Picture> regions, Func<Picture, Fin<IMTLTexture>> textures)
        => regions.Traverse(textures).As().Map(static held => held.Exists(static texture => texture.PixelFormat is MTLPixelFormat.R32Uint));

    internal static Fin<PlannedOperation> Stated(PaintFilter painted, Picture input, PixelExtent size, Func<Picture, Fin<IMTLTexture>> textures)
        => Fault.Unless(painted.Strokes.Count <= (int)imaging_paint_limit.drawings, ImagingReason.Range, painted.Strokes.Count)
            .Bind(_ => Labeled(painted.Regions, textures)).Map(labeled => PlannedOperation.Of(nameof(Planners.imaging_paint_plan), pins => Steps(painted, size, pins),
            painted.Surface.IsSome ? imaging_paint_role.surface : imaging_paint_role.shown, [
                (imaging_paint_role.picture, input), (imaging_paint_role.relief, painted.Relief), (labeled ? imaging_paint_role.labels : imaging_paint_role.numbers, painted.Regions), (imaging_paint_role.form, painted.Lead.Form),
                (imaging_paint_role.outlines, painted.Lead.Outlines), (imaging_paint_role.motion, painted.Lead.Motion.Map(static motion => motion.Vectors)), (imaging_paint_role.air, painted.Air),
                .. painted.Strokes.Bind(static stroke => Seq(stroke.Deposit, stroke.Contact)).Map(static (plane, index) => (imaging_paint_role.drawings + (uint)index, new PlannedSource(plane))),
            ]).Following(painted.Lead.Motion.IsSome));

    private static unsafe imaging_paint_work Steps(PaintFilter painted, PixelExtent size, PinnedMemory pins) {
        PaintedSheet work = painted.Work;
        return new() {
            sheet = work.Sheet.Parameters(working: Gamut.StandardRgb, pixel: (float)(work.Width.Meters / size.Width)), light = work.Light.Parameters(), map = painted.Surface.IfNone(PaintMap.Relief),
            interval = painted.Lead.Moved.Seconds, motion = painted.Lead.Moved.Field,
            media = pins.Of<imaging_paint_medium>(work.Media.Map(static medium => medium.Parameters(working: Gamut.StandardRgb)).ToArray()), medium_count = (uint)work.Media.Count,
            steps = pins.Of<imaging_paint_step>(work.Steps.Map(static step => step.Parameters()).ToArray()), step_count = (uint)work.Steps.Count,
        };
    }
}
