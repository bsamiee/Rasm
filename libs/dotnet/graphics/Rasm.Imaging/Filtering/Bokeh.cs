using System.Numerics;
using System.Numerics.Tensors;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Bokeh {
    public static Fin<int> Taps(ImageFilter.BokehGather gather) {
        Vector4 scale = gather.ChannelScale.IfNone(Vector4.One);
        return from optics in Validated(gather.Fringe, gather.CatEye, gather.Swirl, gather.Highlights)
               from size in Fault.Unless(Vector4.GreaterThanOrEqualAll(scale, Vector4.Zero) && gather.Cap is >= 0d and <= float.MaxValue
                       && gather.Smoothing is >= 0d and < double.PositiveInfinity, ImagingReason.Range, gather)
               from span in Gaussian.Taps(gather.Cap * gather.Iris.Reach * TensorPrimitives.Max([scale.X, scale.Y, scale.Z, scale.W]))
               select span;
    }

    public static Fin<PixelPass> Uniform(
        PixelPass input, PixelExtent extent, Iris iris, double fringe, VaryingNumber radius, WrapMode border,
        Option<Vector4> channels = default, float catEye = 0f, float swirl = 0f, float highlights = 0f)
        => radius.Coverage.Match(
                Some: coverage => Varied(coverage, extent, radius.Least, radius.Value),
                None: () => PixelPass.Table([new Vector4(new Vector3(radius.Value), 1f)])
                    .Map(PixelPass (plane) => new PixelPass.Filtered(plane, new ImageFilter.Scale(extent, Sampling.Linear))))
            .Bind(radii => Gathered(input, new ImageFilter.BokehGather(
                iris, fringe, radii, 0d, radius.Magnitude, channels, catEye, swirl, highlights) { Border = border }));

    public static Fin<Option<PixelPass>> Depth(
        PixelPass input, PixelPass depth, Iris iris, double fringe, Camera camera, VaryingNumber radius,
        Option<UnitsNet.Length> focusDistance = default, Option<LensFocus> lens = default,
        float catEye = 0f, float swirl = 0f, float highlights = 0f) {
        double reach = radius.Magnitude;
        return from valid in Validated(fringe, catEye, swirl, highlights)
               from validFocus in Fault.Unless(focusDistance.ForAll(static d => d > UnitsNet.Length.Zero && double.IsFinite((double)d.Meters)), ImagingReason.Range, focusDistance)
               from optical in lens.Traverse(Optical).As()
               let resolved = optical || (focusDistance || camera.Focus.Map(static held => held.FocusDistance))
                   .Map(focus => new PositionalOperation.BokehDepth((double)focus.Meters, 1.5d * reach, radius))
               from pass in resolved.Traverse(operation => Gathered(input, new ImageFilter.BokehGather(
                   iris, fringe, new PixelPass.Positional(depth, operation), double.Min(operation.Cap / 6d, 2.5d), operation.Cap,
                   CatEye: catEye, Swirl: swirl, Highlights: highlights, Depth: Some(depth)))).As()
               select pass;

        Fin<PositionalOperation.BokehDepth> Optical(LensFocus optical)
            => from projection in camera.Rectilinear.ToFin(Fault.Of(ImagingReason.Unsupported, camera.Lens))
               from focus in focusDistance.Match(
                   Some: distance => LensFocus.Validated(optical.FocalLength, distance, optical.FNumber),
                   None: () => optical)
               select new PositionalOperation.BokehDepth(focus, projection, reach, radius with { Value = reach is 0d ? 0f : (float)(radius.Value / reach) });
    }

    public static Fin<PixelPass> Focal(
        PixelPass input, Iris iris, double fringe, PixelExtent extent, DistanceField region, Matrix3x2 frame, float feather, int power, VaryingNumber cap,
        float catEye = 0f, float swirl = 0f, float highlights = 0f)
        => from shape in Fault.Unless(feather is > 0f and < float.PositiveInfinity && power > 0, ImagingReason.Range, (feather, power))
           let radius = new PixelPass.Generated(extent, new ProceduralField.Focus(region, frame, feather, power, cap.Value))
           let varied = cap.Coverage.Fold<PixelPass>(radius, (plane, coverage) => plane.Times(Varied(coverage, extent, cap.Least, 1f)))
           from gathered in Gathered(input, new ImageFilter.BokehGather(iris, fringe, varied, 0d, cap.Magnitude, CatEye: catEye, Swirl: swirl, Highlights: highlights))
           select gathered;

    private static PixelPass.Point Varied(PixelPass coverage, PixelExtent extent, float least, float value)
        => new(new PixelPass.Filtered(coverage, new ImageFilter.Scale(extent, Sampling.Linear)).Opaque, new ColorTransform.Range(Some((0f, least * value)), Some((1f, value))));

    private static Fin<Unit> Validated(double fringe, float catEye, float swirl, float highlights)
        => Fault.Unless(float.IsFinite((float)fringe) && catEye is >= 0f and <= 1f && float.IsFinite(swirl) && highlights >= 0f && float.IsFinite(float.Exp2(highlights)),
            ImagingReason.Range, (fringe, catEye, swirl, highlights));

    private static Fin<PixelPass> Gathered(PixelPass input, ImageFilter.BokehGather gather)
        => Taps(gather).Map(PixelPass (span) => span is 1 || gather.Iris.Obstruction is 1d ? input : new PixelPass.Filtered(input, gather));
}
