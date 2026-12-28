using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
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
            from drawn in target.Dispatch(KernelRecord.Of(bind => new imaging_outlines {
                pixels = lines.Width.Parameters(plane => bind(plane)), narrowing = lines.WidthByStrength, faded = 1f - lines.Floor,
            }), [Some<MPSImage>(sites), None, Some(line), None, None, Some(strength.IfNone(target.Source)), Some(under)])
            select drawn).Bracket();

    internal static IO<Unit> Outline(Target target, ImageFilter.Outlines outlines)
        => (from depth in target.Scope.Image(outlines.Depth)
            from drawn in outlines.Strokes.Filter(static stroke => !stroke.Sources.IsEmpty).FoldM(
                Option<(MPSTemporaryImage Claims, MPSTemporaryImage Layer)>.None,
                (state, stroke) => Draw(target, stroke, depth, state))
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
        Target target, ContourLine stroke, MPSImage depth, Option<(MPSTemporaryImage Claims, MPSTemporaryImage Layer)> state)
        => from valid in IO.lift(Fault.Unless(
               stroke.Alignment is >= -1f and <= 1f && stroke.Wobble is >= 0f and < float.PositiveInfinity && stroke.Breaks is >= 0f and <= 1f
                   && (stroke is { Wobble: 0f, Breaks: 0f } || stroke.Spacing is > 0f and < float.PositiveInfinity), ImagingReason.Range, stroke))
           let passes = toSeq(stroke.Sources.GroupBy(static source => source.Marks.GetType())
               .SelectMany(static kind => kind.Select(static (source, turn) => (Source: source, Turn: turn)))
               .GroupBy(static held => held.Turn, static held => held.Source)
               .OrderBy(static pass => pass.Key))
           from found in passes.FoldM(Option<MPSTemporaryImage>.None, (prior, guides) => Mark(target, toSeq(guides), depth, prior))
           from marks in IO.lift(found.ToFin(Fault.Of(ImagingReason.NoSamples, stroke.Sources.Count)))
           from claims in target.Scratch
           from claimed in target.Scope.Dispatch(new KernelRecord(ShaderFunction.ImagingOutlineClaim), claims, [Some<MPSImage>(marks), state.Map(static previous => (MPSImage)previous.Claims)])
           from freed in IO.lift(marks.Free)
           from sites in Sites(target, claims, new imaging_distance_transform { first = 0b0001, second = 0b0010 })
           from light in target.Scope.Image(ColorKernels.Lit(stroke.Color))
           from taper in stroke.Width.Taper.Traverse(near => target.Scope.Image(near.Taper)).As()
           from layer in target.Scope.Chain(target.Extent, sites, (read, write) =>
               target.Scope.Dispatch(
                   KernelRecord.Of(bind => stroke.Width.World.Fold(
                       new imaging_outlines {
                           alignment = stroke.Alignment, pixels = stroke.Width.Pixels.Parameters(plane => bind(plane)),
                           near = (float)stroke.Width.Taper.Map(static near => near.Near).IfNone(0d),
                           wobble = stroke.Wobble, breaks = stroke.Breaks, spacing = stroke.Spacing, seed = stroke.Seed,
                       },
                       static (parameters, world) => parameters with { meters = (float)world.Meters, camera = world.Camera.Parameters() })), write,
                   [Some(read), Some<MPSImage>(claims), Some(light), taper, state.Map(static previous => (MPSImage)previous.Layer)]))
           from replaced in IO.lift(() => state.Iter(static previous => { _ = previous.Claims.Free(); _ = previous.Layer.Free(); }))
           select Some((claims, layer));

    private static IO<Option<MPSTemporaryImage>> Mark(Target target, Seq<(ContourMarks Marks, Picture Guide)> sources, MPSImage depth, Option<MPSTemporaryImage> prior)
        => from guides in sources.MapM(source => target.Scope.Image(source.Guide).Map(guide => (source.Marks, Guide: guide))).As()
           from marked in target.Scratch
           let record = sources.Fold(default(imaging_outline_marks), static (held, source) => source.Marks switch {
               ContourMarks.Identity => held,
               ContourMarks.Crease crease => held with { crease = (float)double.Cos(crease.Angle) },
               ContourMarks.Silhouette silhouette => held with { step = (float)silhouette.Step, orthographic = (silhouette.Lens is Projection.Orthographic).Flag },
           })
           from drawn in target.Scope.Dispatch(KernelRecord.Of(record), marked, [
               Some(depth), prior.Map(static image => (MPSImage)image), Guide<ContourMarks.Identity>(guides), None, None, Guide<ContourMarks.Crease>(guides), Guide<ContourMarks.Silhouette>(guides),
           ])
           from freed in IO.lift(() => prior.Iter(static image => image.Free()))
           select Some(marked);

    private static Option<MPSImage> Guide<TMarks>(Seq<(ContourMarks Marks, MPSImage Guide)> guides) where TMarks : ContourMarks
        => guides.Find(static held => held.Marks is TMarks).Map(static held => held.Guide);

    internal static IO<MPSTemporaryImage> Sites(Target target, MPSImage mask, imaging_distance_transform sought) {
        imaging_distance_transform transform = sought with { across = metal_wrap_mode_code.clamp, down = metal_wrap_mode_code.clamp, texel_size = Vector2.One };
        (int width, int height) = (target.Extent.Width, target.Extent.Height);
        return from valid in IO.lift(Fault.Unless(int.Max(width, height) <= short.MaxValue, ImagingReason.Range, target.Extent))
               from storage in target.Scope.Rented((nuint)DistanceTypes.imaging_distance_bytes(transform, (uint)width, (uint)height))
               from swept in Threads(ShaderFunction.ImagingDistanceRows, storage, mask, height, (int)DistanceTypes.imaging_distance_sets(transform))
               from crossed in Threads(ShaderFunction.ImagingDistanceColumns, storage, mask, width, (int)DistanceTypes.imaging_distance_sets(transform))
               from sites in target.Scope.Scratch(target.Extent, format: Labels)
               from labeled in Threads(ShaderFunction.ImagingDistanceSites, storage, sites, width, height)
               select sites;

        IO<Unit> Threads(ShaderFunction function, IMTLBuffer storage, MPSImage image, int columns, int rows)
            => (new KernelRecord(function) with { Grid = KernelGrid.Threads(columns, rows), Buffers = [new BufferRange(storage), KernelRecord.Rows(transform)] })
                .Encode(target.Scope.Stream, [Some(image.Texture)]);
    }
}
