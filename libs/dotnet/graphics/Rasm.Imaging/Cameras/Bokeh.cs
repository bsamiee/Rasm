using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record BokehShape(Iris Iris, double Fringe = 0d, float CatEye = 0f, float Swirl = 0f, float Highlights = 0f) {
    internal Fin<Unit> Valid
        => Fault.Unless(float.IsFinite((float)Fringe) && CatEye is >= 0f and <= 1f && float.IsFinite(Swirl) && Highlights >= 0f && float.IsFinite(float.Exp2(Highlights)),
            ImagingReason.Range, (Fringe, CatEye, Swirl, Highlights));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Bokeh {
    internal static Fin<Picture> Uniform(Picture input, PixelExtent extent, BokehShape shape, VaryingNumber radius, WrapMode border, Option<Vector4> channels = default)
        => radius.Coverage.Match(
                Some: coverage => Varied(coverage, extent, radius.Least, radius.Value),
                None: () => Picture.Table([new Vector4(new Vector3(radius.Value), 1f)])
                    .Map(Picture (plane) => new Picture.Filtered(plane, new ImageFilter.Scale(extent, Sampling.Linear))))
            .Bind(radii => Gathered(input, shape, radii, radius.Magnitude, gather => gather with { ChannelScale = channels, Border = border }));

    internal static Fin<Option<Picture>> Depth(
        Picture input, Picture depth, BokehShape shape, Camera camera, VaryingNumber radius,
        Option<UnitsNet.Length> focusDistance = default, Option<LensFocus> lens = default, Option<Vector3> focusNormal = default) {
        double reach = radius.Magnitude;
        return from valid in shape.Valid
               from validFocus in Fault.Unless(focusDistance.ForAll(static d => d > UnitsNet.Length.Zero && double.IsFinite((double)d.Meters)), ImagingReason.Range, focusDistance)
               from optical in lens.Traverse(Optical).As()
               from stated in (focusDistance || camera.Focus.Map(static held => held.FocusDistance)).Filter(_ => optical.IsNone && reach is not 0d)
                   .Traverse(focus => LensFocus.Blurring(camera.Lens, focus, reach / camera.Lens.Extent.Height)).As()
               let scale = radius with { Value = reach is 0d ? 0f : (float)(radius.Value / reach) }
               from pass in (optical.Map(focus => (Focus: focus, Cap: reach)) || stated.Map(focus => (Focus: focus, Cap: 1.5d * reach)))
                   .Traverse(resolved => Gathered(input, shape,
                       new Picture.Positional(depth, new PositionalOperation.BokehDepth(
                           focusNormal.Fold(resolved.Focus, static (focus, normal) => focus.Facing(normal)), camera.Lens, resolved.Cap, scale)),
                       resolved.Cap, gather => gather with { Smoothing = double.Min(resolved.Cap / 6d, 2.5d), Depth = Some(depth) })).As()
               select pass;

        Fin<LensFocus> Optical(LensFocus optical)
            => from projection in camera.Rectilinear.ToFin(Fault.Of(ImagingReason.Unsupported, camera.Lens))
               from focus in focusDistance.Match(
                   Some: distance => LensFocus.Validated(optical.FocalLength, distance, optical.FNumber, optical.Tilt, optical.Swing, optical.Curvature),
                   None: () => optical)
               select focus;
    }

    internal static Fin<Picture> Focal(
        Picture input, BokehShape shape, PixelExtent extent, DistanceField region, Matrix3x2 frame, float feather, int power, VaryingNumber cap)
        => from falloff in Fault.Unless(feather is > 0f and < float.PositiveInfinity && power > 0, ImagingReason.Range, (feather, power))
           let radius = new Picture.Generated(extent, new ProceduralField.Focus(region, frame, feather, power, cap.Value))
           let varied = cap.Coverage.Fold<Picture>(radius, (plane, coverage) => plane.Times(Varied(coverage, extent, cap.Least, 1f)))
           from gathered in Gathered(input, shape, varied, cap.Magnitude, identity)
           select gathered;

    private static Picture.Point Varied(Picture coverage, PixelExtent extent, float least, float value)
        => new(new Picture.Filtered(coverage, new ImageFilter.Scale(extent, Sampling.Linear)).Opaque, new ColorTransform.Range(Some((0f, least * value)), Some((1f, value))));

    private static Fin<Picture> Gathered(Picture input, BokehShape shape, Picture radii, double cap, Func<ImageFilter.BokehGather, ImageFilter.BokehGather> varied) {
        ImageFilter.BokehGather gather = varied(new(shape, radii, 0d, cap));
        return gather.Taps.Map(Picture (span) => span is 1 || shape.Iris.Obstruction is 1d ? input : new Picture.Filtered(input, gather));
    }
}
