using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Contours {
    internal const MPSImageFeatureChannelFormat Labels = MPSImageFeatureChannelFormat.Unorm16;

    internal static IO<Unit> Line(Target target, ImageFilter.Lines lines)
        => (from valid in IO.lift(Fault.Unless(
                lines.Width.Value is >= 0f and < float.PositiveInfinity && float.IsFinite(lines.Width.Least) && float.IsFinite(lines.Threshold)
                    && lines.Floor is >= 0f and <= 1f && lines.WidthByStrength is >= 0f and <= 1f,
                ImagingReason.Range, (lines.Width, lines.Threshold, lines.Floor, lines.WidthByStrength)))
            from line in target.Scope.Image(ColorKernels.Lit(lines.Line))
            from under in lines.Underlay.Match(Some: target.Read, None: () => target.Scope.Image(ColorKernels.Lit(lines.Under)))
            from sites in Sites(target, target.Source, new imaging_distance_transform { threshold = lines.Threshold, first = 0b0111 })
            from strength in lines.Strength.Traverse(target.Scope.Image).As()
            from drawn in target.Dispatch(Parameters.Of(bind => lines.Parameters(lines.Width.Parameters(plane => bind(plane)))).Called("imaging_lines"),
                [sites, strength.IfNone(target.Source), line, under])
            select drawn).Bracket();

    internal static IO<Unit> Outline(Target target, ImageFilter.Outlines outlines)
        => (from depth in target.Scope.Image(outlines.Depth)
            from drawn in outlines.Strokes.Filter(static stroke => !stroke.Sources.IsEmpty).FoldM(
                Option<(MPSTemporaryImage Claims, MPSTemporaryImage Layer)>.None,
                (state, stroke) => Draw(target, outlines, stroke, depth, state))
            from light in target.Scope.Image(ColorKernels.Lit(outlines.Paper))
            from sheet in target.Scratch
            from filled in IO.lift(() => {
                using MPSImageAdd covered = new(target.Scope.Renderer.Device) {
                    PrimaryScale = outlines.Paper.Linear.W, SecondaryScale = 0f, PrimaryStrideInPixels = new MTLSize(0, 0, 0), SecondaryStrideInPixels = new MTLSize(0, 0, 0),
                };
                covered.EncodeToCommandBuffer(target.Scope.Stream.Settled(), light, light, sheet);
                return unit;
            })
            from composited in drawn.Match(
                Some: layers => target.Scope.Layered([(PixelKernels.Composited(BlendingMode.Normal.Composite(outlines.Depth, outlines.Depth, 1f, [])), layers.Layer)], sheet, target.Destination),
                None: () => target.Scope.Copy(sheet, target.Destination, target.Extent))
            select composited).Bracket();

    private static IO<Option<(MPSTemporaryImage Claims, MPSTemporaryImage Layer)>> Draw(
        Target target, ImageFilter.Outlines outlines, ContourLine stroke, MPSImage depth, Option<(MPSTemporaryImage Claims, MPSTemporaryImage Layer)> state)
        => from valid in IO.lift(Fault.Unless(
               stroke.Alignment is >= -1f and <= 1f && stroke.Wobble is >= 0f and < float.PositiveInfinity && stroke.Breaks is >= 0f and <= 1f
                   && (stroke is { Wobble: 0f, Breaks: 0f } || stroke.Spacing is > 0f and < float.PositiveInfinity), ImagingReason.Range, stroke))
           from found in stroke.Sources.FoldM(
            Option<MPSTemporaryImage>.None,
            (prior, source) => target.Scope.Image(source.Guide).Bind(guide => Mark(target, outlines, source.Marks, guide, depth, prior)))
           from marks in IO.lift(found.ToFin(Fault.Of(ImagingReason.NoSamples, stroke.Sources.Count)))
           from claims in target.Scratch
           from claimed in target.Scope.Dispatch(new Outline_claim { first = state.IsNone.Flag }, claims, [marks, state.Map(static previous => previous.Claims).IfNone(marks)])
           from freed in IO.lift(marks.Free)
           from sites in Sites(target, claims, new imaging_distance_transform { first = 0b0001, second = 0b0010 })
           from light in target.Scope.Image(ColorKernels.Lit(stroke.Color))
           from taper in stroke.Width.Taper.Traverse(near => target.Scope.Image(near.Taper)).As()
           from layer in target.Scope.Chain(target.Extent, sites, (read, write) =>
               target.Scope.Dispatch(
                   Parameters.Of(bind => stroke.Width.World.Fold(
                       new Outlines_parameters {
                           alignment = stroke.Alignment, first = state.IsNone.Flag, pixels = stroke.Width.Pixels.Parameters(plane => bind(plane)),
                           has_taper = stroke.Width.Taper.IsSome.Flag, near = (float)stroke.Width.Taper.Map(static near => near.Near).IfNone(0d),
                           has_world_width = stroke.Width.World.IsSome.Flag,
                           wobble = stroke.Wobble, breaks = stroke.Breaks, spacing = stroke.Spacing, seed = stroke.Seed,
                       },
                       static (parameters, world) => parameters with { meters = (float)world.Meters, camera = world.Camera.Parameters() }))
                       .Called(outlines), write,
                   [read, claims, light, taper.IfNone(light), state.Match(Some: static previous => previous.Layer, None: () => light)]))
           from replaced in IO.lift(() => state.Iter(static previous => { _ = previous.Claims.Free(); _ = previous.Layer.Free(); }))
           select Some((claims, layer));

    private static IO<Option<MPSTemporaryImage>> Mark(
        Target target, ImageFilter.Outlines outlines, ContourMarks marks, MPSImage guide, MPSImage depth, Option<MPSTemporaryImage> prior)
        => from marked in target.Scratch
           let first = prior.IsNone.Flag
           let parameters = marks switch {
               ContourMarks.Identity ids => Parameters.Of(new Outlines_identity_parameters { first = first }).Called(outlines, ids),
               ContourMarks.Silhouette silhouette => Parameters.Of(new Outlines_silhouette_parameters {
                   first = first, step_squared = (float)(silhouette.Step * silhouette.Step), orthographic = (silhouette.Lens is Projection.Orthographic).Flag,
               }).Called(outlines, silhouette, taps: 9L),
               ContourMarks.Crease crease => Parameters.Of(new Outlines_crease_parameters { first = first, cosine = (float)double.Cos(crease.Angle) })
                   .Called(outlines, crease),
           }
           from drawn in target.Scope.Dispatch(parameters, marked, [guide, depth, prior.Match(Some: static image => image, None: () => depth)])
           from freed in IO.lift(() => prior.Iter(static image => image.Free()))
           select Some(marked);

    internal static IO<MPSTemporaryImage> Sites(Target target, MPSImage mask, imaging_distance_transform sought) {
        imaging_distance_transform transform = sought with { across = metal_wrap_mode_code.clamp, down = metal_wrap_mode_code.clamp, texel_size = Vector2.One };
        (int width, int height) = (target.Extent.Width, target.Extent.Height);
        return from valid in IO.lift(Fault.Unless(int.Max(width, height) <= short.MaxValue, ImagingReason.Range, target.Extent))
               from storage in target.Scope.Rented((nuint)DistanceTypes.imaging_distance_bytes(transform, (uint)width, (uint)height))
               from swept in Threads(storage, "imaging_distance_rows", mask, height, (int)DistanceTypes.imaging_distance_sets(transform), 2L * width)
               from crossed in Threads(storage, "imaging_distance_columns", mask, width, (int)DistanceTypes.imaging_distance_sets(transform), 3L * height)
               from sites in target.Scope.Scratch(target.Extent, format: Labels)
               from labeled in Threads(storage, "imaging_distance_sites", sites, width, height, 2L)
               select sites;

        IO<Unit> Threads(IMTLBuffer storage, string kernel, MPSImage image, int columns, int rows, long steps)
            => MetalRenderer.Threads(target.Scope.Stream, kernel, new MTLSize(columns, rows, 1), steps, transform, 1, [(storage, 0u)], Some(image.Texture));
    }
}
