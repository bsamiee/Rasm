using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Skies {
    internal static Fin<Work> Encode(ProceduralField.SkyProfile profile, PixelExtent extent)
        => Fault.Unless(profile.Band is > 0f and <= 1f, ImagingReason.Range, profile.Band)
            .Map<Work>(_ => new Work.Kernel(Kernel(new Sky_profile { band = profile.Band }) with {
                Block = (extent.Width, extent.Height),
                Collective = Some(new ThreadgroupShape(new MTLSize((nint)InternalMetalTypes.sky_profile_threads, 1, 1))),
                WorkUnits = InternalMetalTypes.sky_profile_threads * (4L + 2L + 4L * 5L),
            }, profile.Input.Cons(profile.Matte.ToSeq())));

    internal static Fin<Work> Encode(ProceduralField.SkyKey sky, PixelExtent frame)
        => from retention in Fault.Unless(sky.ReachRetention is >= 0f and <= 1f, ImagingReason.Range, sky.ReachRetention)
           let step = 1 + frame.ShortSide / PixelExtent.Reference.ShortSide
           from extent in PixelExtent.Validated(frame.Width / step, frame.Height / step)
           let stride = (int)InternalMetalTypes.sky_coarse_stride
           from coarseExtent in PixelExtent.Validated((extent.Width - 1) / stride + 1, (extent.Height - 1) / stride + 1)
           let source = extent == frame ? sky.Input : new PixelPass.Filtered(sky.Input, new ImageFilter.Scale(extent, Sampling.Linear))
           let key = new PixelPass.Kernel(Unary("sky_key", 5L), source.Cons(sky.Profile.Cons(sky.Matte.ToSeq())), extent)
           let coarse = new PixelPass.Kernel(
               Unary("sky_coarse", (long)int.Min(extent.Width, stride + 2) * int.Min(extent.Height, stride + 2)), [key], coarseExtent)
           from row in PixelExtent.Validated(coarseExtent.Width, 1)
           from column in PixelExtent.Validated(1, coarseExtent.Height)
           let scans = Seq((Axis: 2u, Line: column), (Axis: 0u, Line: row), (Axis: 1u, Line: row), (Axis: 3u, Line: column)).Map(scan =>
               new PixelKernel<Sky_sweep>(new Sky_sweep { axis = scan.Axis, retention = sky.ReachRetention }) {
                   Block = Some(scan.Line), Taps = 3L * scan.Line.Width * scan.Line.Height,
               }).Strict()
           let marked = new PixelPass.Point(coarse, new ColorTransform.Affine(new Matrix4x4(0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 1f, 1f, 1f, 0f, 0f, 0f, 0f, 1f)))
           let reached = (scans + scans).Fold(marked, (PixelPass prior, PixelKernel<Sky_sweep> scan) => new PixelPass.Kernel(scan, [coarse, prior], coarseExtent))
           let matte = new PixelPass.Kernel(Unary("sky_matte", 56L), [source, key, reached], extent)
           select (Work)Kernel(Unary("sky_refine", 9L), [sky.Input, matte]);
}
