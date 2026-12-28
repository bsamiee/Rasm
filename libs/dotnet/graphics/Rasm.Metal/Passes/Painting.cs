using System.Runtime.InteropServices;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Painting {
    internal static IO<Unit> Hatch(Target target, ImageFilter.Hatched hatched) {
        const int Ratio = (int)InternalMetalTypes.hatch_most_ratio;
        return (from valid in IO.lift(Fault.Unless(
                    hatched.Layers.Count <= (int)InternalMetalTypes.hatch_most_layers && hatched.Following is >= 0f and <= 1f && hatched.Layers.ForAll(static layer =>
                        layer.Spacing is >= 1f and < float.PositiveInfinity && layer.Length >= 1f && layer.Length <= Ratio * layer.Spacing && layer.Width >= 0f && layer.Width <= layer.Spacing
                            && layer.Onset is >= 0f and <= 1f && layer.Softness is >= 0f and <= 1f && layer.Jitter is >= 0f and <= 1f
                            && layer.Shortening is >= 0f and <= 1f && layer.Thinning is >= 0f and <= 1f && layer.Taper is >= 0f and <= 1f), ImagingReason.Range, hatched))
                from structure in hatched.Following > 0f ? Filtering.Structure(target, hatched.Smoothing).Map(static held => (MPSImage)held) : IO.pure(target.Source)
                from drawn in target.Dispatch(KernelPrograms.Kernel(new Hatching {
                    ink = hatched.Ink, paper = hatched.Paper, luminance = hatched.Working.Luminance, angle = (float)hatched.Hand.Radians, following = hatched.Following,
                    layers = (uint)hatched.Layers.Count, seed = hatched.Seed,
                }, 1L + hatched.Layers.Count * 3L * (Ratio + 3L)) with {
                    Companion = MemoryMarshal.AsBytes(new ReadOnlySpan<Hatch_layer>([.. hatched.Layers.Map(static layer => new Hatch_layer {
                        angle = (float)layer.Turn.Radians, spacing = layer.Spacing, length = layer.Length, width = layer.Width, onset = layer.Onset, softness = layer.Softness, jitter = layer.Jitter,
                        shortening = layer.Shortening, thinning = layer.Thinning, taper = layer.Taper,
                    })])).ToArray(),
                }, [target.Source, structure])
                select drawn).Bracket();
    }

    internal static IO<Unit> Wash(Target target, ImageFilter.Watercolor wash) {
        KernelDispatch Stage(string entry, long taps) => Parameters.Of(new Watercolor {
            water = wash.Water, unevenness = wash.Unevenness, wavelength = wash.Wavelength, staining = wash.Staining, flow = wash.Flow, spreading = wash.Spreading,
            relief = wash.Relief, drying = wash.Drying, rim = wash.Rim, settling = wash.Settling, granulation = wash.Granulation, ending = wash.Ending, bare = wash.Bare,
            paper_repeat = wash.PaperRepeat, paper_angle = (float)wash.PaperTurn.Radians, seed = wash.Seed, paper_white = wash.PaperWhite, scattering = wash.Scattering,
        }).Called(entry, taps) with { Constants = [((int)InternalMetalTypes.region_constant_numbers, wash.Regions.IsSome.Flag)] };
        return (from valid in IO.lift(Fault.Unless(
                    wash.Steps is >= 0 and <= 512 && wash.Wavelength is >= 1f and < float.PositiveInfinity && wash.PaperRepeat is > 0f and < float.PositiveInfinity
                        && wash.Flow is >= 0f and <= 0.25f && wash.Spreading is >= 0f and <= 0.25f && wash.Ending >= 0.01f, ImagingReason.Range, wash))
                from paper in target.Scope.Image(wash.Paper)
                from regions in wash.Regions.Traverse(target.Read).As()
                from sheet in target.Scratch
                from first in target.Scratch
                from stain in target.Scratch
                from laid in target.Scope.Dispatch(Stage("watercolor_laid", 3L), first, [target.Source, paper], additionalDestinations: [stain, sheet])
                from dried in toSeq(Range(0, wash.Steps)).FoldM((Floating: first, Settled: stain), (held, _) =>
                    from next in target.Scratch
                    from settled in target.Scratch
                    from spread in target.Scope.Dispatch(Stage("watercolor_spread", regions.IsSome ? 17L : 12L), next, [held.Floating, held.Settled, sheet, .. regions.ToSeq()], additionalDestinations: [settled])
                    from freed in IO.lift(held.Floating.Free)
                    from released in IO.lift(held.Settled.Free)
                    select (Floating: next, Settled: settled))
                from drawn in target.Scope.Dispatch(Stage("watercolor_dried", 3L), target.Destination, [target.Source, dried.Floating, dried.Settled])
                select drawn).Bracket();
    }

    internal static IO<Unit> Stipple(Target target, ImageFilter.Stippled stippled) {
        (int width, int height) = (target.Extent.Width, target.Extent.Height);
        int columns = int.Clamp((int)double.Ceiling(double.Sqrt((double)stippled.Dots * width / height)), int.Min(width, 1 + (stippled.Dots - 1) / height), width);
        int rows = 1 + (stippled.Dots - 1) / columns;
        KernelDispatch Stage(string entry, long taps = 1L) => Parameters.Of(new Stippling {
            ink = stippled.Ink, paper = stippled.Paper, luminance = stippled.Working.Luminance, least_radius = stippled.LeastRadius, greatest_radius = stippled.GreatestRadius,
            jitter = stippled.Jitter, relaxation = stippled.Relaxation, power = stippled.Power, faint = stippled.Faint, width = (uint)width, height = (uint)height,
            columns = (uint)columns, rows = (uint)rows, dots = (uint)stippled.Dots, seed = stippled.Seed,
        }).Called(entry, taps);
        return (from valid in IO.lift(Fault.Unless(
                    stippled.Dots > 0 && stippled.Dots <= (long)width * height && stippled.Rounds is >= 0 and <= 64 && stippled.LeastRadius >= 0f
                        && stippled.GreatestRadius >= stippled.LeastRadius && stippled.GreatestRadius < float.PositiveInfinity && stippled.Power is > 0f and <= 16f, ImagingReason.Range, stippled))
                from grid in IO.lift(PixelExtent.Validated(columns, rows))
                from state in target.Scope.Rented(sizeof(uint) * ((nuint)width * (nuint)height + InternalMetalTypes.stipple_sum_words * (nuint)columns * (nuint)rows))
                from first in target.Scope.Scratch(grid)
                from started in target.Scope.Dispatch(Stage("stipple_seeds"), first, [])
                from settled in toSeq(Range(0, stippled.Rounds)).FoldM(first, (held, _) => target.Scope.Chain(grid, held, (seeds, next) =>
                    (from labels in Cells(state, seeds)
                     from measured in target.Scope.Dispatch(Stage("stipple_measure", 2L), target.Source, [labels], Some(state))
                     from moved in target.Scope.Dispatch(Stage("stipple_centroid", 2L), next, [seeds], Some(state))
                     select moved).Bracket()))
                from cells in Cells(state, settled)
                from drawn in target.Scope.Dispatch(Stage("stipple_dots", 15L), target.Destination, [target.Source, cells, settled], Some(state))
                select drawn).Bracket();

        IO<MPSTemporaryImage> Cells(IMTLBuffer state, MPSImage seeds)
            => from cleared in target.Scope.Stream.Blit(blit => blit.FillBuffer(state, new NSRange(0, (nint)state.Length), 0))
               from stamped in target.Scope.Dispatch(Stage("stipple_stamp"), seeds, [], Some(state))
               from sites in target.Scope.Scratch(target.Extent, format: Contours.Labels)
               from labeled in target.Scope.Dispatch(Stage("stipple_labels"), sites, [], Some(state))
               from flooded in Contours.Flood(target, sites, float.Max(width, height))
               select flooded;
    }
}
