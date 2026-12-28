using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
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
            from form in hatched.Following is 0f || hatched.Guides.IsEmpty
                ? IO.pure(Option<MPSImage>.None) : Filtering.Structure(target, hatched.Smoothing, hatched.Guides, outlines).Map(Some)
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

    internal static IO<Unit> Wash(Target target, ImageFilter.Watercolor wash) {
        KernelRecord Stage(ShaderFunction function) => KernelRecord.Of(new Watercolor {
            water = wash.Water, unevenness = wash.Unevenness, wavelength = wash.Wavelength, staining = wash.Staining, flow = wash.Flow, spreading = wash.Spreading,
            relief = wash.Relief, drying = wash.Drying, rim = wash.Rim, settling = wash.Settling, granulation = wash.Granulation, ending = wash.Ending, bare = wash.Bare,
            paper_repeat = wash.PaperRepeat, paper_angle = (float)wash.PaperTurn.Radians, seed = wash.Seed, paper_white = wash.PaperWhite, scattering = wash.Scattering,
        }).Called(function) with { Constants = [(InternalMetalTypes.region_constant_numbers, wash.Regions.IsSome.Flag)] };
        return (from valid in IO.lift(Fault.Unless(
                    wash.Steps is >= 0 and <= 512 && wash.Wavelength is >= 1f and < float.PositiveInfinity && wash.PaperRepeat is > 0f and < float.PositiveInfinity
                        && wash.Flow is >= 0f and <= 0.25f && wash.Spreading is >= 0f and <= 0.25f && wash.Ending >= 0.01f, ImagingReason.Range, wash))
                from paper in target.Scope.Image(wash.Paper)
                from regions in wash.Regions.Traverse(target.Read).As()
                from sheet in target.Scratch
                from first in target.Scratch
                from stain in target.Scratch
                from laid in target.Scope.Dispatch(Stage(ShaderFunction.WatercolorLaid), first, [stain, sheet, target.Source, paper])
                from dried in toSeq(Range(0, wash.Steps)).FoldM((Floating: first, Settled: stain), (held, _) =>
                    from next in target.Scratch
                    from settled in target.Scratch
                    from spread in target.Scope.Dispatch(Stage(ShaderFunction.WatercolorSpread), next, [settled, held.Floating, held.Settled, sheet, regions])
                    from freed in IO.lift(held.Floating.Free)
                    from released in IO.lift(held.Settled.Free)
                    select (Floating: next, Settled: settled))
                from drawn in target.Scope.Dispatch(Stage(ShaderFunction.WatercolorDried), target.Destination, [target.Source, dried.Floating, dried.Settled])
                select drawn).Bracket();
    }

    internal static IO<Unit> Stipple(Target target, ImageFilter.Stippled stippled) {
        (int width, int height) = (target.Extent.Width, target.Extent.Height);
        int columns = int.Clamp((int)double.Ceiling(double.Sqrt((double)stippled.Dots * width / height)), int.Min(width, 1 + (stippled.Dots - 1) / height), width);
        int rows = 1 + (stippled.Dots - 1) / columns;
        KernelRecord Stage(ShaderFunction function, params Seq<KernelBuffer> rows) => KernelRecord.Of(new Stippling {
            ink = stippled.Ink, paper = stippled.Paper, luminance = stippled.Working.Luminance, least_radius = stippled.LeastRadius, greatest_radius = stippled.GreatestRadius,
            jitter = stippled.Jitter, relaxation = stippled.Relaxation, power = stippled.Power, faint = stippled.Faint, width = (uint)width, height = (uint)height,
            columns = (uint)columns, rows = (uint)rows, dots = (uint)stippled.Dots, seed = stippled.Seed,
        }).Called(function) with { Buffers = rows };
        return (from valid in IO.lift(Fault.Unless(
                    stippled.Dots > 0 && stippled.Dots <= (long)width * height && stippled.Rounds is >= 0 and <= 64 && stippled.LeastRadius >= 0f
                        && stippled.GreatestRadius >= stippled.LeastRadius && stippled.GreatestRadius < float.PositiveInfinity && stippled.Power is > 0f and <= 16f, ImagingReason.Range, stippled))
                from grid in IO.lift(PixelExtent.Validated(columns, rows))
                from state in target.Scope.Rented(sizeof(uint) * ((nuint)width * (nuint)height + InternalMetalTypes.stipple_sum_words * (nuint)columns * (nuint)rows))
                from first in target.Scope.Scratch(grid)
                from started in target.Scope.Dispatch(Stage(ShaderFunction.StippleSeeds), first, [])
                from settled in toSeq(Range(0, stippled.Rounds)).FoldM(first, (held, _) => target.Scope.Chain(grid, held, (seeds, next) =>
                    (from labels in Cells(state, seeds)
                     from measured in target.Scope.Dispatch(Stage(ShaderFunction.StippleMeasure, new BufferRange(state)), target.Source, [labels])
                     from moved in target.Scope.Dispatch(Stage(ShaderFunction.StippleCentroid, new BufferRange(state)), next, [seeds])
                     select moved).Bracket()))
                from cells in Cells(state, settled)
                from drawn in target.Scope.Dispatch(Stage(ShaderFunction.StippleDots, new BufferRange(state)), target.Destination, [target.Source, cells, settled])
                select drawn).Bracket();

        IO<MPSTemporaryImage> Cells(IMTLBuffer state, MPSImage seeds)
            => from cleared in target.Scope.Stream.Blit(blit => blit.FillBuffer(state, new NSRange(0, (nint)state.Length), 0))
               from stamped in target.Scope.Dispatch(Stage(ShaderFunction.StippleStamp, new BufferRange(state)), seeds, [])
               from marks in target.Scope.Scratch(target.Extent, format: Contours.Labels)
               from labeled in target.Scope.Dispatch(Stage(ShaderFunction.StippleLabels, new BufferRange(state)), marks, [])
               from sites in Contours.Sites(target, marks, new imaging_distance_transform { first = 0b0001 })
               from freed in IO.lift(marks.Free)
               select sites;
    }
}
