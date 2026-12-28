using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using MathNet.Numerics.LinearAlgebra;
using MathNet.Numerics.LinearAlgebra.Factorization;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ColorChart {
    public static ColorChart ColorCheckerClassic { get; } = new(6, 21, [
        new(0.1136398927f, 0.09832436105f, 0.047793811f), new(0.3811104477f, 0.336202304f, 0.1852590702f), new(0.1652470004f, 0.1785519348f, 0.2546024121f),
        new(0.1114392339f, 0.1346792679f, 0.05239320311f), new(0.2419823988f, 0.2287175998f, 0.3282104382f), new(0.30451114f, 0.4143554688f, 0.344352688f),
        new(0.4073691399f, 0.3126416159f, 0.05130591012f), new(0.1200518326f, 0.1091090233f, 0.2874447494f), new(0.2915036416f, 0.188999956f, 0.09736350318f),
        new(0.08353888545f, 0.06276662955f, 0.1042075686f), new(0.3427379502f, 0.4331759409f, 0.08330791241f), new(0.4769723742f, 0.4293377578f, 0.06005041429f),
        new(0.06809095613f, 0.05596214063f, 0.2077405936f), new(0.1413517689f, 0.2233437582f, 0.07287461742f), new(0.2143728424f, 0.127800835f, 0.03868150726f),
        new(0.5888922356f, 0.5992976803f, 0.07077420003f), new(0.299122798f, 0.1895114577f, 0.2213469194f), new(0.1247966941f, 0.180609913f, 0.2913392383f),
        new(0.8436985288f, 0.8806903203f, 0.6936778752f), new(0.5665335579f, 0.5899709702f, 0.4828473821f), new(0.3495921991f, 0.3648652066f, 0.3013565492f),
        new(0.1835495863f, 0.1906228754f, 0.1566717383f), new(0.08448968042f, 0.08817234828f, 0.07391630753f), new(0.03042544265f, 0.03151319431f, 0.02656724434f),
    ]);
    public static ColorChart SpyderCheckr24 { get; } = new(6, 21, [
        new(0.3076822512f, 0.4234772396f, 0.3374520529f), new(0.2452835592f, 0.2348654227f, 0.3416765010f), new(0.1037198781f, 0.1279977883f, 0.0523456534f),
        new(0.1692686551f, 0.1858660205f, 0.2666809013f), new(0.3952982368f, 0.3553099128f, 0.1928659515f), new(0.1113998964f, 0.0966807861f, 0.0490883941f),
        new(0.3888763433f, 0.2946518384f, 0.0431458486f), new(0.1172593609f, 0.1098191865f, 0.2771796138f), new(0.2996723782f, 0.1951990129f, 0.1039804505f),
        new(0.0917247784f, 0.0693130081f, 0.1219016829f), new(0.3562702838f, 0.4446769162f, 0.0880911399f), new(0.5038320114f, 0.4391253963f, 0.0603927928f),
        new(0.1208589631f, 0.1795378021f, 0.2854043683f), new(0.2990686680f, 0.1930314394f, 0.2271268085f), new(0.6242483660f, 0.6326192430f, 0.0712084288f),
        new(0.2194131115f, 0.1230703602f, 0.0384412857f), new(0.1438849866f, 0.2259240844f, 0.0741006071f), new(0.0669023563f, 0.0544993983f, 0.2116807502f),
        new(0.8886310787f, 0.9226861820f, 0.7490419119f), new(0.5669540573f, 0.5894253744f, 0.4798162851f), new(0.3432548507f, 0.3572595422f, 0.2897947815f),
        new(0.1838367508f, 0.1913948585f, 0.1556906989f), new(0.0807065939f, 0.0838392766f, 0.0677486804f), new(0.0248551698f, 0.0258980980f, 0.0222499522f),
    ]);

    public int Columns { get; }
    public int Neutral { get; }
    public Seq<Vector3> D50 { get; }

    public int Rows => D50.Count / Columns;

    [MethodShape]
    public static Fin<ColorChart> Validated(int columns, int neutral, Seq<Vector3> d50) {
        Seq<Vector3> patches = d50.Strict();
        return (Fault.Unless(columns > 0 && patches.Count % columns is 0 && neutral >= 0 && neutral < patches.Count,
                ImagingReason.Degenerate, (columns, neutral, patches.Count)), Finite(patches))
            .Apply((_, _) => new ColorChart(columns, neutral, patches)).As();
    }

    internal static Fin<Seq<Unit>> Finite(Seq<Vector3> patches)
        => patches.Map(static (patch, index) => Fault.Unless(Vector3.AllWhereAllBitsSet(Vector3.IsFinite(patch)), ImagingReason.Range, patch, index)).Traverse(identity).As();
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ChartSamples {
    private static readonly Matrix4x4 s_adaptation = Gamut.Columns(new(xyzConfig: XyzConfiguration.D50), ColourSpace.Xyz, new(xyzConfig: XyzConfiguration.D65), ColourSpace.Xyz);

    public ColorChart Chart { get; }
    public Gamut Gamut { get; }
    public Seq<Vector3> Patches { get; }

    public static ChartSamples Reference(ColorChart chart, Gamut gamut) {
        Matrix4x4 matrix = s_adaptation * gamut.FromXyz;
        return new(chart, gamut, chart.D50.Map(xyz => Vector3.Transform(xyz, matrix)).Strict());
    }

    [MethodShape]
    public static Fin<ChartSamples> Validated(ColorChart chart, Gamut gamut, Seq<Vector3> patches) {
        Seq<Vector3> values = patches.Strict();
        return (Fault.Unless(values.Count == chart.D50.Count, ImagingReason.Miscounted, values.Count), ColorChart.Finite(values))
            .Apply((_, _) => new ChartSamples(chart, gamut, values)).As();
    }

    [Description("Mix of channels that takes these patches to the target's, how far it magnifies an error of measurement, and the same change as an exposure and a mixer")]
    public Fin<(ColorTransform.Affine Transform, double Condition, Fin<(SceneExposure Exposure, ChannelMixer Mixer)> Grade)> Fitted(ChartSamples target)
        => from _ in Fault.Unless(Chart == target.Chart, ImagingReason.Mismatch, (Chart, target.Chart))
           from enough in Fault.Unless(Patches.Count >= 3, ImagingReason.Degenerate, Patches.Count)
           let factored = Rows().QR(QRMethod.Thin)
           let rank = factored.R.Svd(computeVectors: false).Rank
           from determined in Fault.Unless(rank is 3, ImagingReason.Degenerate, rank)
           let solved = factored.Solve(target.Rows())
           let decomposed = solved.Svd(computeVectors: false)
           from full in Fault.Unless(decomposed.Rank is 3, ImagingReason.Degenerate, decomposed.Rank)
           let matrix = solved.ToColumnMajorArray()
           let transform = Scaled(matrix, 1d)
           from finite in Fault.Unless(TensorPrimitives.IsFiniteAll<float>(transform), ImagingReason.Range, decomposed.L2Norm)
           select (new ColorTransform.Affine(Gamut.Homogeneous(transform, 3)), decomposed.ConditionNumber, Grade(matrix, Neutral(), target.Neutral()));

    private static Fin<(SceneExposure Exposure, ChannelMixer Mixer)> Grade(double[] matrix, double source, double target) {
        double exposure = target / source;
        float[] mix = Scaled(matrix, exposure);
        return source > 0d && target > 0d && double.IsNormal(exposure) && TensorPrimitives.IsFiniteAll<float>(mix)
            ? (new SceneExposure((float)double.Log2(exposure)), new ChannelMixer(new Vector3(mix), new Vector3(mix.AsSpan(3)), new Vector3(mix.AsSpan(6))))
            : Fault.Of(ImagingReason.Range, (source, target));
    }

    private static float[] Scaled(double[] matrix, double exposure) => [.. matrix.Select(value => (float)(value / exposure))];

    private Matrix<double> Rows() => Matrix<double>.Build.Dense(Patches.Count, 3, (row, channel) => Patches[row][channel]);

    private double Neutral() {
        (Vector3 luma, Vector3 patch) = (Gamut.Luminance, Patches[Chart.Neutral]);
        return (double)luma.X * patch.X + (double)luma.Y * patch.Y + (double)luma.Z * patch.Z;
    }
}

public sealed record ChartPlacement {
    private static readonly Seq<Vector2> s_corners = [Vector2.Zero, Vector2.UnitX, Vector2.One, Vector2.UnitY];

    private ChartPlacement(ColorChart chart, FrameQuad quad, float footprint) => (Chart, Quad, Footprint) = (chart, quad, footprint);

    public ColorChart Chart { get; }
    public FrameQuad Quad { get; }
    public float Footprint { get; }

    [Description("View the chart is placed in, taken out of a picture that goes all the way around. None places it in the picture itself")]
    public Option<(PanoramaView View, LensProjection.Rectilinear Lens)> Panorama { get; init; }

    [MethodShape]
    public static Fin<ChartPlacement> Validated(ColorChart chart, FrameQuad quad, float footprint)
        => Fault.Unless(footprint is > 0f and <= 1f, ImagingReason.Range, footprint).Map(_ => new ChartPlacement(chart, quad, footprint));

    public static Fin<ChartPlacement> Centered(ColorChart chart, RectangleF bounds, float share, float footprint)
        => Fault.Unless(share is > 0f and < float.PositiveInfinity && !bounds.IsEmpty, ImagingReason.Range, (bounds, share))
            .Bind(_ => {
                float aspect = (float)chart.Columns / chart.Rows;
                float width = float.Min(float.Min(bounds.Width, bounds.Height * aspect), float.Sqrt(share * bounds.Width * bounds.Height * aspect));
                RectangleF area = RectangleF.Inflate(bounds, (width - bounds.Width) / 2f, (width / aspect - bounds.Height) / 2f);
                return FrameQuad.Validated(new(area.Left, area.Top), new(area.Right, area.Top), new(area.Right, area.Bottom), new(area.Left, area.Bottom))
                    .Bind(quad => Validated(chart, quad, footprint));
            });

    public Seq<Seq<Vector2>> Footprints {
        get {
            Vector2 grid = new(Chart.Columns, Chart.Rows);
            Seq<Vector2> corners = s_corners.Map(corner => Vector2.Lerp(new Vector2(0.5f), corner, Footprint)).Strict();
            Matrix4x4 projection = Quad.Homography;
            return toSeq(Range(0, Chart.D50.Count)).Map(patch => {
                (int row, int column) = int.DivRem(patch, Chart.Columns);
                Vector2 cell = new(column, row);
                return corners.Map(corner => {
                    Vector4 at = Vector4.Transform((corner + cell) / grid, projection);
                    return at.AsVector2() / at.W;
                }).Strict();
            }).Strict();
        }
    }

    [Description("What speaks against the placement: a mirrored chart, its corner angles where one lies further from a right angle than the skew allowed, and the patches beyond the frame")]
    public (bool Mirrored, Option<(Angle Smallest, Angle Largest)> Skewed, Seq<int> Outside) Findings(PixelExtent frame, Angle skew) {
        Seq<Vector2> corners = [Quad.TopLeft, Quad.TopRight, Quad.BottomRight, Quad.BottomLeft];
        Seq<Angle> angles = corners
            .Map((corner, index) => (Previous: corners[(index + 3) % 4] - corner, Next: corners[(index + 1) % 4] - corner))
            .Map(static sides => Angle.FromRadians(double.Atan2(float.Abs(Vector2.Cross(sides.Previous, sides.Next)), Vector2.Dot(sides.Previous, sides.Next)))).Strict();
        Angle right = Angle.FromRadians(double.Pi / 2d);
        (Angle smallest, Angle largest) = (angles.Min(right), angles.Max(right));
        Vector2 limit = Panorama.Map(static held => held.Lens.Extent).IfNone(frame).Point(Vector2.One);
        return (Quad.Mirrored,
            smallest < right - skew || largest > right + skew ? Some((smallest, largest)) : None,
            Footprints.Map((points, patch) => (points, patch)).Filter(row => row.points.Exists(point => Vector2.Clamp(point, Vector2.Zero, limit) != point))
                .Map(static row => row.patch).Strict());
    }
}
