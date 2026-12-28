using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using static Rasm.Metal.Pictures.KernelRecord;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Skies {
    internal static Fin<Work> Encode(ProceduralField.SkyProfile profile, PixelExtent extent)
        => Fault.Unless(profile.Band is > 0f and <= 1f, ImagingReason.Range, profile.Band)
            .Map<Work>(_ => Dispatch(KernelRecord.Of(new Sky_profile { band = profile.Band }) with { Grid = KernelGrid.Groups(1) }, [profile.Input, .. profile.Matte.ToSeq()]));

    internal static Fin<Work> Encode(ProceduralField.SkyKey sky, PixelExtent frame)
        => from retention in Fault.Unless(sky.ReachRetention is >= 0f and <= 1f, ImagingReason.Range, sky.ReachRetention)
           let step = 1 + frame.ShortSide / PixelExtent.Reference.ShortSide
           from extent in PixelExtent.Validated(frame.Width / step, frame.Height / step)
           let stride = (int)InternalMetalTypes.sky_coarse_stride
           from coarseExtent in PixelExtent.Validated((extent.Width - 1) / stride + 1, (extent.Height - 1) / stride + 1)
           let source = extent == frame ? sky.Input : new Picture.Filtered(sky.Input, new ImageFilter.Scale(extent, Sampling.Linear))
           let key = Kernel(ShaderFunction.SkyKey).Drawn(extent, source, sky.Profile, KernelResource.Of(sky.Matte))
           let coarse = Kernel(ShaderFunction.SkyCoarse).Drawn(coarseExtent, key)
           let rows = KernelGrid.Threads(1, coarseExtent.Height)
           let columns = KernelGrid.Threads(coarseExtent.Width)
           let scans = Seq((Axis: 2u, Lines: columns), (Axis: 0u, Lines: rows), (Axis: 1u, Lines: rows), (Axis: 3u, Lines: columns))
           let marked = new Picture.Point(coarse, new ColorTransform.Affine(new Matrix4x4(0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 1f, 1f, 1f, 0f, 0f, 0f, 0f, 1f)))
           let reached = (scans + scans).Fold((Picture)marked, (prior, scan) => new KernelRun(
               PixelKernel.Of(new Sky_sweep { axis = scan.Axis, retention = sky.ReachRetention }) with { Reads = [coarse, prior] }, new KernelOutput.Picture(coarseExtent)) { Grid = scan.Lines }.Picture())
           let matte = Kernel(ShaderFunction.SkyMatte).Drawn(extent, source, key, reached)
           select (Work)Dispatch(new KernelRecord(ShaderFunction.SkyRefine), [sky.Input, matte]);
}
