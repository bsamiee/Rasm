using System.Numerics;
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
    static Iris() {
        GaussLegendreRule rule = new(-1d, 1d, 16);
        Quadrature = [.. rule.Abscissas.Zip(rule.Weights, static (node, weight) => new Vector2((float)node, (float)weight))];
    }

    public static ImmutableArray<Vector2> Quadrature { get; }

    public int Blades { get; }
    public double Rotation { get; }
    public double Roundness { get; }
    public double Obstruction { get; }
    public double Squeeze { get; }

    public double Circumradius {
        get {
            double arc = 2d * double.Asin(Roundness * double.SinPi(1d / Blades));
            double segment = Roundness is 0d ? 0d : (arc - double.Sin(arc)) / (Roundness * Roundness);
            return double.Sqrt(double.Tau / (Blades * (double.SinPi(2d / Blades) + segment)));
        }
    }

    public double Reach => Circumradius / double.Min(Squeeze, 1d);

    static partial void ValidateFactoryArguments(
        ref Fault<ImagingReason>? validationError, ref int blades, ref double rotation, ref double roundness, ref double obstruction, ref double squeeze)
        => validationError = blades >= 3 && double.IsFinite(rotation) && roundness is >= 0d and <= 1d && obstruction is >= 0d and <= 1d
            && squeeze is >= 0.5d and <= 2d
                ? null
                : Fault.Of(ImagingReason.Range, (blades, rotation, roundness, obstruction, squeeze));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Bokeh {
    public static Fin<PixelPass> Uniform(
        PixelPass input, PixelExtent extent, Iris iris, double fringe, VaryingNumber radius, WrapMode border,
        Option<Vector4> channels = default, float catEye = 0f, float swirl = 0f, float highlights = 0f)
        => from valid in Validated(fringe, catEye, swirl, highlights)
           from plane in radius.Coverage.Match(
               Some: coverage => {
                   float minimum = radius.Least * radius.Value;
                   Matrix4x4 gain = Matrix4x4.CreateScale(radius.Value - minimum) with { Translation = new Vector3(minimum) };
                   return new PixelPass.Point(coverage.Opaque, new ColorTransform.Affine(gain));
               },
               None: () => PixelPass.Table([new Vector4(new Vector3(radius.Value), 1f)]))
           let radii = new PixelPass.Filtered(plane, new ImageFilter.Scale(extent, Sampling.Linear))
           from gathered in Gathered(input, new ImageFilter.BokehGather(
               iris, fringe, radii, 0d, Gaussian.Reach(radius), channels, catEye, swirl, highlights) { Border = border })
           select gathered;

    public static Fin<Option<PixelPass>> Depth(
        PixelPass input, PixelPass depth, Iris iris, double fringe, Camera camera, VaryingNumber radius,
        Option<UnitsNet.Length> focusDistance = default, Option<LensFocus> lens = default,
        float catEye = 0f, float swirl = 0f, float highlights = 0f) {
        double reach = Gaussian.Reach(radius);
        return from valid in Validated(fringe, catEye, swirl, highlights)
               from validFocus in Fault.Unless(focusDistance.ForAll(static d => d > UnitsNet.Length.Zero && double.IsFinite((double)d.Meters)), ImagingReason.Range, focusDistance)
               from optics in lens.Traverse(Optical).As()
               let resolved = optics.Match(
                   Some: optical => Some((
                       Cap: reach,
                       Operation: new PositionalOperation.BokehDepth(optical.Focus, optical.Projection, reach, radius with { Value = reach is 0d ? 0f : (float)(radius.Value / reach) }))),
                   None: () => (focusDistance || camera.Focus.Map(static held => held.FocusDistance))
                       .Map(focus => (
                           Cap: 1.5d * reach,
                           Operation: new PositionalOperation.BokehDepth((double)focus.Meters, 1.5d * reach, radius))))
               from pass in resolved.Traverse(GatherItem).As()
               select pass;

        Fin<(Projection.Rectilinear Projection, LensFocus Focus)> Optical(LensFocus optical)
            => from projection in camera.Rectilinear.ToFin(Fault.Of(ImagingReason.Unsupported, camera.Lens))
               from focus in focusDistance.Match(
                   Some: distance => LensFocus.Validated(optical.FocalLength, distance, optical.FNumber),
                   None: () => optical)
               select (projection, focus);

        Fin<PixelPass> GatherItem((double Cap, PositionalOperation.BokehDepth Operation) item)
            => Gathered(input, new ImageFilter.BokehGather(
                iris, fringe, new PixelPass.Positional(depth, item.Operation), double.Min(item.Cap / 6d, 2.5d), item.Cap,
                CatEye: catEye, Swirl: swirl, Highlights: highlights, Depth: Some(depth)));
    }

    public static Fin<PixelPass> Focal(
        PixelPass input, Iris iris, double fringe, PixelExtent extent, DistanceField region, Matrix3x2 frame, float feather, int power, VaryingNumber cap,
        float catEye = 0f, float swirl = 0f, float highlights = 0f)
        => from valid in Validated(fringe, catEye, swirl, highlights)
           from shape in Fault.Unless(float.IsFinite(feather) && feather > 0f && power > 0, ImagingReason.Range, (feather, power))
           let radius = new PixelPass.Generated(extent, new ProceduralField.Focus(region, frame, feather, power, cap.Value))
           let varied = cap.Coverage.Fold<PixelPass>(radius, (plane, coverage) => {
               PixelPass sampled = new PixelPass.Filtered(coverage, new ImageFilter.Scale(extent, Sampling.Linear));
               Matrix4x4 gain = Matrix4x4.CreateScale(1f - cap.Least) with { Translation = new Vector3(cap.Least) };
               return plane.Times(new PixelPass.Point(sampled, new ColorTransform.Affine(gain)));
           })
           from gathered in Gathered(input, new ImageFilter.BokehGather(iris, fringe, varied, 0d, Gaussian.Reach(cap), CatEye: catEye, Swirl: swirl, Highlights: highlights))
           select gathered;

    private static Fin<Unit> Validated(double fringe, float catEye, float swirl, float highlights)
        => Fault.Unless(double.IsFinite(fringe) && catEye is >= 0f and <= 1f && float.IsFinite(swirl) && highlights is >= 0f and < float.PositiveInfinity,
            ImagingReason.Range, (fringe, catEye, swirl, highlights));

    private static Fin<PixelPass> Gathered(PixelPass input, ImageFilter.BokehGather gather)
        => Gaussian.Taps(gather.Cap * gather.Iris.Reach)
            .Map(PixelPass (span) => span is 1 || gather.Iris.Obstruction is 1d ? input : new PixelPass.Filtered(input, gather));
}
