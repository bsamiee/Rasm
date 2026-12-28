using System.Numerics;
using System.Numerics.Tensors;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Filtering;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Iris {
    public static ImmutableArray<Vector2> Quadrature { get; } = [.. new GaussLegendreRule(-1d, 1d, 16).Samples];

    public int Blades { get; }
    public double Rotation { get; }
    public double Roundness { get; }
    public double Obstruction { get; }
    public double Squeeze { get; }

    public double Circumradius {
        get {
            double arc = 2d * double.Asin(Roundness * double.SinPi(1d / Blades));
            double segment = Roundness is 0d ? 0d : (arc - double.Sin(arc)) / Roundness / Roundness;
            return double.Sqrt(double.Tau / (Blades * (double.SinPi(2d / Blades) + segment)));
        }
    }

    public double Reach => Circumradius / double.Min(Squeeze, 1d);

    internal (double Across, double Down) Footprint(double radius, double transition) {
        double reach = radius * Circumradius + transition / 2d;
        return (reach / Squeeze, reach);
    }

    static partial void ValidateFactoryArguments(
        ref Fault<ImagingReason>? validationError, ref int blades, ref double rotation, ref double roundness, ref double obstruction, ref double squeeze)
        => validationError = blades >= 3 && double.IsFinite(rotation) && roundness is >= 0d and <= 1d && obstruction is >= 0d and <= 1d
            && squeeze is >= 0.5d and <= 2d
                ? null
                : Fault.Of(ImagingReason.Range, (blades, rotation, roundness, obstruction, squeeze));
}

public sealed record BokehShape(Iris Iris, double Fringe = 0d, float CatEye = 0f, float Swirl = 0f, float Highlights = 0f) {
    internal Fin<Unit> Valid
        => Fault.Unless(float.IsFinite((float)Fringe) && CatEye is >= 0f and <= 1f && float.IsFinite(Swirl) && Highlights >= 0f && float.IsFinite(float.Exp2(Highlights)),
            ImagingReason.Range, (Fringe, CatEye, Swirl, Highlights));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Bokeh {
    public static Fin<int> Taps(ImageFilter.BokehGather gather) {
        Vector4 scale = gather.ChannelScale.IfNone(Vector4.One);
        return from optics in new BokehShape(gather.Iris, gather.Fringe, gather.CatEye, gather.Swirl, gather.Highlights).Valid
               from size in Fault.Unless(Vector4.GreaterThanOrEqualAll(scale, Vector4.Zero) && gather.Cap is >= 0d and <= float.MaxValue
                       && gather.Smoothing is >= 0d and < double.PositiveInfinity, ImagingReason.Range, gather)
               from span in Gaussian.Taps(gather.Cap * gather.Iris.Reach * TensorPrimitives.Max([scale.X, scale.Y, scale.Z, scale.W]))
               select span;
    }

    public static Fin<PixelPass> Uniform(PixelPass input, PixelExtent extent, BokehShape shape, VaryingNumber radius, WrapMode border, Option<Vector4> channels = default)
        => radius.Coverage.Match(
                Some: coverage => Varied(coverage, extent, radius.Least, radius.Value),
                None: () => PixelPass.Table([new Vector4(new Vector3(radius.Value), 1f)])
                    .Map(PixelPass (plane) => new PixelPass.Filtered(plane, new ImageFilter.Scale(extent, Sampling.Linear))))
            .Bind(radii => Gathered(input, shape, radii, radius.Magnitude, gather => gather with { ChannelScale = channels, Border = border }));

    public static Fin<Option<PixelPass>> Depth(
        PixelPass input, PixelPass depth, BokehShape shape, Camera camera, VaryingNumber radius,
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
                       new PixelPass.Positional(depth, new PositionalOperation.BokehDepth(resolved.Focus, camera.Lens, resolved.Cap, scale) { FocusNormal = focusNormal }),
                       resolved.Cap, gather => gather with { Smoothing = double.Min(resolved.Cap / 6d, 2.5d), Depth = Some(depth) })).As()
               select pass;

        Fin<LensFocus> Optical(LensFocus optical)
            => from projection in camera.Rectilinear.ToFin(Fault.Of(ImagingReason.Unsupported, camera.Lens))
               from focus in focusDistance.Match(
                   Some: distance => LensFocus.Validated(optical.FocalLength, distance, optical.FNumber),
                   None: () => optical)
               select focus;
    }

    public static Fin<PixelPass> Focal(
        PixelPass input, BokehShape shape, PixelExtent extent, DistanceField region, Matrix3x2 frame, float feather, int power, VaryingNumber cap)
        => from falloff in Fault.Unless(feather is > 0f and < float.PositiveInfinity && power > 0, ImagingReason.Range, (feather, power))
           let radius = new PixelPass.Generated(extent, new ProceduralField.Focus(region, frame, feather, power, cap.Value))
           let varied = cap.Coverage.Fold<PixelPass>(radius, (plane, coverage) => plane.Times(Varied(coverage, extent, cap.Least, 1f)))
           from gathered in Gathered(input, shape, varied, cap.Magnitude, identity)
           select gathered;

    private static PixelPass.Point Varied(PixelPass coverage, PixelExtent extent, float least, float value)
        => new(new PixelPass.Filtered(coverage, new ImageFilter.Scale(extent, Sampling.Linear)).Opaque, new ColorTransform.Range(Some((0f, least * value)), Some((1f, value))));

    private static Fin<PixelPass> Gathered(PixelPass input, BokehShape shape, PixelPass radii, double cap, Func<ImageFilter.BokehGather, ImageFilter.BokehGather> varied) {
        ImageFilter.BokehGather gather = varied(new(shape.Iris, shape.Fringe, radii, 0d, cap, CatEye: shape.CatEye, Swirl: shape.Swirl, Highlights: shape.Highlights));
        return Taps(gather).Map(PixelPass (span) => span is 1 || shape.Iris.Obstruction is 1d ? input : new PixelPass.Filtered(input, gather));
    }
}
