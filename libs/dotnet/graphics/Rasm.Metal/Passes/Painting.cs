using System.Numerics;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Painting {
    internal static IO<Unit> Hatch(Target target, ImageFilter.Hatched hatched) {
        const int Most = (int)MediaTypes.hatch_most_layers;
        return (from valid in IO.lift(Fault.Unless(
                    hatched.Layers.Count <= Most && hatched.Following is >= 0f and <= 1f && hatched.Toning is >= 0f and <= 1f
                        && hatched.Layers.ForAll(static layer => layer.spacing is >= 1f and < float.PositiveInfinity && layer.pitch is > 0f and < float.PositiveInfinity), ImagingReason.Range, hatched))
                from relief in hatched.Relief.Traverse(held => target.Scope.Image(held.Picture)).As()
                from form in hatched.Following > 0f
                    ? Filtering.Structure(target, hatched.Smoothing, hatched.Guides).Map(static held => Some<MPSImage>(held)) : IO.pure(Option<MPSImage>.None)
                from rows in hatched.Layers.MapM(layer => form.IsSome || layer.crowding != Vector2.Zero
                    ? Rows(target, hatched, layer, form).Map(Some) : IO.pure(Option<(MPSImage Stripes, MPSImage Waves)>.None)).As()
                let slots = toSeq(Range(0, Most)).Map(index => rows.At(index).Flatten())
                from drawn in target.Scope.Dispatch(KernelRecord.Of(new Hatching {
                    ink = hatched.Ink, paper = hatched.Paper, luminance = hatched.Working.Luminance, hand = (float)hatched.Hand.Radians, following = hatched.Following, toning = hatched.Toning,
                    bend = hatched.Relief.Map(static held => held.Bend).IfNone(0f), relief = hatched.Relief.Map(static held => held.Kind).IfNone(Hatch_relief.none),
                    layers = (uint)hatched.Layers.Count, seed = hatched.Seed,
                }).Called(ShaderFunction.ImagingHatching) with {
                    Buffers = [KernelRecord.Rows<Hatch_layer>([.. hatched.Layers])],
                }, target.Destination, [Some(target.Source), relief, .. slots.Map(static slot => slot.Map(static held => held.Stripes)), .. slots.Map(static slot => slot.Map(static held => held.Waves)), .. toSeq(Range(0, Most + 1)).Map(static _ => Option<MPSImage>.None)])
                select drawn).Bracket();
    }

    private static IO<(MPSImage Stripes, MPSImage Waves)> Rows(Target target, ImageFilter.Hatched hatched, Hatch_layer layer, Option<MPSImage> form) {
        const float TexelsPerRow = 4f;
        const float FewestTexels = 2.5f;
        Vector3 light = hatched.Working.Luminance;
        Stripes stated = new() {
            spacing = layer.spacing, pitch = layer.pitch, stagger = layer.stagger, angle = layer.angle, hand = (float)hatched.Hand.Radians,
            following = hatched.Following, crowding = layer.crowding, middle = 0.5f, reach = 4f, tone = new Vector4(-light, 0f), ground = 1f,
        };
        float closest = float.Clamp(float.Pow(stated.middle, -stated.crowding.X), 1f, stated.reach);
        float ratio = float.Min(float.Max(TexelsPerRow, FewestTexels * closest) / layer.spacing, 1f);
        (int width, int height) = (Scaled(target.Extent.Width), Scaled(target.Extent.Height));
        Stripes solved = stated with { spacing = layer.spacing * width / target.Extent.Width };
        int levels = 33 - BitOperations.LeadingZeroCount((uint)(int.Max(width, height) - 1));
        return from size in IO.lift(PixelExtent.Validated(width, height))
               from laid in target.Scope.Scratch(size)
               from waves in target.Scope.Dispatch(KernelRecord.Of(solved).Called(ShaderFunction.ImagingStripeWaves), laid, [form, layer.crowding == Vector2.Zero ? None : Some(target.Source)])
               from settled in toSeq(Range(0, levels)).Rev().FoldM(Option<MPSImage>.None, (above, level) =>
                   Staged(Stripes_stage.descent, level, laid, above)
                       .Bind(first => toSeq(Range(0, (int)InternalMetalTypes.stripes_rounds)).FoldM(first, (held, _) => Staged(Stripes_stage.round, level, laid, Some(held))).As())
                       .Map(Some)).As()
               from finished in Staged(Stripes_stage.finish, 0, laid, settled)
               from upright in Staged(Stripes_stage.waves, 0, laid, settled)
               from stripes in Staged(Stripes_stage.mean, 0, upright, Some(finished))
               select (stripes, upright);

        int Scaled(int side) => int.Max(1, (int)float.Ceiling(ratio * side));

        IO<MPSImage> Staged(Stripes_stage stage, int level, MPSImage waves, Option<MPSImage> held)
            => from size in IO.lift(PixelExtent.Validated((width + (1 << level) - 1) >> level, (height + (1 << level) - 1) >> level))
               from image in target.Scope.Scratch(size)
               from written in target.Scope.Dispatch(KernelRecord.Of(solved with { level = (uint)level }).Called(ShaderFunction.ImagingStripes) with {
                   Constants = [((int)InternalMetalTypes.stripes_constant_stage, (uint)stage)],
               }, image, [Some(waves), held])
               select (MPSImage)image;
    }

    internal static IO<Unit> Wash(Target target, ImageFilter.Watercolor wash) {
        KernelRecord Stage(ShaderFunction function) => KernelRecord.Of(new Watercolor {
            water = wash.Water, unevenness = wash.Unevenness, wavelength = wash.Wavelength, staining = wash.Staining, flow = wash.Flow, spreading = wash.Spreading,
            relief = wash.Relief, drying = wash.Drying, rim = wash.Rim, settling = wash.Settling, granulation = wash.Granulation, ending = wash.Ending, bare = wash.Bare,
            paper_repeat = wash.PaperRepeat, paper_angle = (float)wash.PaperTurn.Radians, seed = wash.Seed, paper_white = wash.PaperWhite, scattering = wash.Scattering,
        }).Called(function) with { Constants = [((int)InternalMetalTypes.region_constant_numbers, wash.Regions.IsSome.Flag)] };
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
