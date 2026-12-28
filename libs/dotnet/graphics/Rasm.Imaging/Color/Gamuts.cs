using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics;
using System.Runtime.Intrinsics;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using SixLabors.ImageSharp.Metadata.Profiles.Cicp;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial record Gamut : IConvertible<string> {
    private const string PrimariesForm = "primaries";
    private static readonly WhitePoint s_d65 = XyzConfiguration.D65.WhitePoint;

    private readonly Vector256<float> _primaries;
    private readonly Configuration _native;

    private Gamut(RgbConfiguration rgb) {
        Configuration = new(rgb);
        ToXyz = Columns(Configuration, ColourSpace.RgbLinear, Configuration, ColourSpace.Xyz);
        FromXyz = Columns(Configuration, ColourSpace.Xyz, Configuration, ColourSpace.RgbLinear);
        _native = Configuration.Xyz.WhitePoint == rgb.WhitePoint ? Configuration : new(rgb, new XyzConfiguration(rgb.WhitePoint));
        Matrix4x4 native = _native == Configuration ? ToXyz : Columns(_native, ColourSpace.RgbLinear, _native, ColourSpace.Xyz);
        Luminance = new Vector3(native.M12, native.M22, native.M32);
        _primaries = Primaries(rgb.ChromaticityR, rgb.ChromaticityG, rgb.ChromaticityB, rgb.WhitePoint.Chromaticity);
    }

    private Gamut(Chromaticity red, Chromaticity green, Chromaticity blue, WhitePoint white, Option<string> name = default)
        : this(new RgbConfiguration(red, green, blue, white, identity, identity, name.IfNone(() =>
            string.Join(':', PrimariesForm.Cons(Seq(red, green, blue, white.Chromaticity).Bind(static point => Seq(point.X, point.Y)).Map(static coordinate => coordinate.ToString(CultureInfo.InvariantCulture))))))) { }

    public Configuration Configuration { get; }
    public Matrix4x4 ToXyz { get; }
    internal Matrix4x4 FromXyz { get; }
    public Vector3 Luminance { get; }

    [Description("Red, green, blue and white in x and y, as a file states them")]
    internal Seq<double> Coordinates
        => Seq(Configuration.Rgb.ChromaticityR, Configuration.Rgb.ChromaticityG, Configuration.Rgb.ChromaticityB, Configuration.Rgb.WhitePoint.Chromaticity).Bind(static point => Seq(point.X, point.Y)).Strict();

    public Vector4 Linear(Unicolour color) {
        Unicolour held = color.ConvertToConfiguration(Configuration);
        return new(Vector(held.RgbLinear), (float)held.Alpha.A);
    }

    public bool Equals([NotNullWhen(true)] Gamut? other) => other is not null && _primaries == other._primaries;

    public override int GetHashCode() => _primaries.GetHashCode();

    public static Fin<Gamut> Of(Chromaticity red, Chromaticity green, Chromaticity blue, WhitePoint white) {
        Vector256<float> stated = Primaries(red, green, blue, white.Chromaticity);
        return Known.Find(known => Vector256.Sum(Vector256.Abs(known._primaries - stated)) < 1e-3f).Match(Some: Fin.Succ, None: () => Validated(red, green, blue, white));
    }

    internal static Fin<Gamut> Of(Seq<double> stated)
        => Fault.Unless(stated.Count is 8, ImagingReason.Miscounted, stated)
            .Bind(_ => Of(new(stated[0], stated[1]), new(stated[2], stated[3]), new(stated[4], stated[5]), new WhitePoint(stated[6], stated[7])));

    internal static Fin<Gamut> Of(Matrix4x4 toXyz, Vector3 white) {
        Chromaticity neutral = Point(white);
        return Of(Point(toXyz.X.AsVector3()), Point(toXyz.Y.AsVector3()), Point(toXyz.Z.AsVector3()), new WhitePoint(neutral.X, neutral.Y));

        static Chromaticity Point(Vector3 xyz) => new WhitePoint(xyz.X, xyz.Y, xyz.Z).Chromaticity;
    }

    internal Fin<Gamut> Inset(Vector3 inset, Vector3 rotation) {
        RgbConfiguration rgb = Configuration.Rgb;
        Chromaticity white = rgb.WhitePoint.Chromaticity;
        return (inset, rotation) == default ? this : Validated(
            Moved(rgb.ChromaticityR, inset.X, rotation.X), Moved(rgb.ChromaticityG, inset.Y, rotation.Y), Moved(rgb.ChromaticityB, inset.Z, rotation.Z), rgb.WhitePoint);

        Chromaticity Moved(Chromaticity primary, double share, double turn) {
            (double sin, double cos) = double.SinCos(double.Atan2(primary.Y - white.Y, primary.X - white.X) + turn);
            (double red, double green, double blue) = new Unicolour(_native, ColourSpace.Xyz, cos, sin, -cos - sin).RgbLinear.Tuple;
            double reach = (share - 1d) * white.Y / double.Min(red, double.Min(green, blue));
            return new(white.X + reach * cos, white.Y + reach * sin);
        }
    }

    private static Fin<Gamut> Validated(Chromaticity red, Chromaticity green, Chromaticity blue, WhitePoint white)
        => from stated in Try.lift(() => new Gamut(red, green, blue, white)).Run()
               .MapFail(error => Fault.Of(ImagingReason.Degenerate, (red, green, blue, white), inner: error))
           from valid in Fault.Unless(
               float.IsNormal(stated.ToXyz.GetDeterminant())
               && Matrix<float>.Build.Dense(3, 3, (row, column) => stated.ToXyz[row, column]).ConditionNumber() < 1d / Precision.SinglePrecision,
               ImagingReason.Degenerate, (red, green, blue, white))
           select stated;

    private static Vector256<float> Primaries(Chromaticity red, Chromaticity green, Chromaticity blue, Chromaticity white)
        => Vector256.Create((float)red.X, (float)red.Y, (float)green.X, (float)green.Y, (float)blue.X, (float)blue.Y, (float)white.X, (float)white.Y);

    // --- [CATALOG]

    public static Gamut StandardRgb { get; } = new(RgbConfiguration.StandardRgb) { Key = "standard-rgb", InteropId = "lin_rec709_scene", Cicp = CicpColorPrimaries.ItuRBt709_6 };
    public static Gamut DisplayP3 { get; } = new(RgbConfiguration.DisplayP3) { Key = "display-p3", InteropId = "lin_p3d65_scene", Cicp = CicpColorPrimaries.SmpteEg432_1 };
    public static Gamut Rec2020 { get; } = new(RgbConfiguration.Rec2020) { Key = "rec2020", InteropId = "lin_rec2020_scene", Cicp = CicpColorPrimaries.ItuRBt2020_2 };
    public static Gamut Acescg { get; } = new(RgbConfiguration.Acescg) { Key = "acescg", InteropId = "lin_ap1_scene" };
    public static Gamut EGamut { get; } = new(new(0.8, 0.3177), new(0.18, 0.9), new(0.065, -0.0805), s_d65, "E-Gamut") { Key = "e-gamut", InteropId = "blender:lin_egamut_scene" };

    public static Seq<Gamut> Known { get; } = [
        StandardRgb, DisplayP3, Rec2020,
        new(RgbConfiguration.Rec601Line625) { Key = "rec601-line-625", Cicp = CicpColorPrimaries.ItuRBt601_7_625 },
        new(RgbConfiguration.Rec601Line525) { Key = "rec601-line-525", Cicp = CicpColorPrimaries.ItuRBt601_7_525 },
        new(RgbConfiguration.Ntsc) { Key = "ntsc", Cicp = CicpColorPrimaries.ItuRBt470_6M },
        new(new(0.681, 0.319), new(0.243, 0.692), new(0.145, 0.049), RgbConfiguration.Ntsc.WhitePoint, "Generic Film") { Key = "generic-film", Cicp = CicpColorPrimaries.GenericFilm },
        new(new(0.63, 0.34), new(0.295, 0.605), new(0.155, 0.077), s_d65, "EBU Tech. 3213-E") { Key = "ebu-tech-3213-e", Cicp = CicpColorPrimaries.EbuTech3213E },
        new(RgbModels.DisplayP3.R, RgbModels.DisplayP3.G, RgbModels.DisplayP3.B, new(0.314, 0.351), "DCI-P3") { Key = "dci-p3", Cicp = CicpColorPrimaries.SmpteRp431_2 },
        new(RgbConfiguration.A98) { Key = "a98", InteropId = "lin_adobergb_scene" },
        Acescg,
        new(RgbConfiguration.Aces20651) { Key = "aces20651", InteropId = "lin_ap0_scene" },
        new(RgbConfiguration.ProPhoto) { Key = "pro-photo" },
        EGamut,
        new(new(0.684, 0.313), new(0.221, 0.848), new(0.0861, -0.102), s_d65, "ARRI Wide Gamut 3") { Key = "arri-wide-gamut-3" },
        new(new(0.7347, 0.2653), new(0.1424, 0.8576), new(0.0991, -0.0308), s_d65, "ARRI Wide Gamut 4") { Key = "arri-wide-gamut-4" },
        new(new(0.73, 0.28), new(0.14, 0.855), new(0.1, -0.05), s_d65, "S-Gamut3") { Key = "s-gamut3" },
        new(new(0.766, 0.275), new(0.225, 0.8), new(0.089, -0.087), s_d65, "S-Gamut3.Cine") { Key = "s-gamut3-cine" },
        new(new(0.740464264304292, 0.27936437475066), new(0.089241145423286, 0.893809528608105), new(0.110488236673827, -0.052579333080476), s_d65, "Venice S-Gamut3") { Key = "venice-s-gamut3" },
        new(new(0.775901871567345, 0.274502392854799), new(0.188682902773355, 0.828684937020288), new(0.101337382499301, -0.089187517306263), s_d65, "Venice S-Gamut3.Cine") { Key = "venice-s-gamut3-cine" },
        new(new(0.74, 0.27), new(0.17, 1.14), new(0.08, -0.1), s_d65, "Cinema Gamut") { Key = "cinema-gamut" },
        new(new(0.780308, 0.304253), new(0.121595, 1.493994), new(0.095612, -0.084589), s_d65, "REDWideGamutRGB") { Key = "red-wide-gamut-rgb" },
        new(new(0.73, 0.28), new(0.165, 0.84), new(0.1, -0.03), s_d65, "V-Gamut") { Key = "v-gamut" },
        new(new(0.71, 0.31), new(0.21, 0.88), new(0.09, -0.08), s_d65, "D-Gamut") { Key = "d-gamut" },
        new(new(0.698480461493841, 0.193026445370121), new(0.329555378387345, 1.024596624134644), new(0.108442631407675, -0.034678569754016), s_d65, "Protune Native") { Key = "protune-native" },
        new(new(0.7177215, 0.3171181), new(0.228041, 0.861569), new(0.1005841, -0.0820452), s_d65, "Blackmagic Wide Gamut") { Key = "blackmagic-wide-gamut" },
        new(new(0.8, 0.313), new(0.1682, 0.9877), new(0.079, -0.1155), s_d65, "DaVinci Wide Gamut") { Key = "davinci-wide-gamut" },
        new(new(0.725, 0.301), new(0.221, 0.814), new(0.068, -0.076), s_d65, "Apple Wide Gamut") { Key = "apple-wide-gamut" },
    ];

    internal Option<string> InteropId { get; private init; }
    internal Option<CicpColorPrimaries> Cicp { get; private init; }
    private Option<string> Key { get; init; }

    internal static Option<Gamut> OfInterop(string id) => Known.Find(known => known.InteropId == Some(id));

    public string ToValue() => Key.IfNone(Configuration.Rgb.Name);

    public static Fault<ImagingReason>? Validate(string? value, IFormatProvider? provider, out Gamut? item) {
        (Fault<ImagingReason>? rejection, item) = Fault.Validate(value, Read, ImagingReason.Malformed);
        return rejection;
    }

    private static Fin<Gamut> Read(string value)
        => value.Split(':') switch {
            [PrimariesForm, .. { Length: 8 } stated] => toSeq(stated)
                .Traverse(Transfer.Number<double>).As().Bind(static at => Of(at)),
            [PrimariesForm, ..] => Fault.Of(ImagingReason.Malformed, value),
            _ => Known.Find(known => known.Key == Some(value)).ToFin(Fault.Of(ImagingReason.Missing, value)),
        };

    // --- [CONVERSION]

    [Description("Light in these primaries as light in the target's, with its white carried over")]
    public Matrix4x4 MatrixTo(Gamut target) => this == target ? Matrix4x4.Identity : ToXyz * target.FromXyz;

    public Matrix4x4 Adapting(WhitePoint source, Option<WhitePoint> destination = default, Option<ChromaticAdaptation> transform = default)
        => ToXyz
        * Columns(
            new(xyzConfig: new(source, Configuration.Xyz.Observer, transform.IfNone(ChromaticAdaptation.Bradford))), ColourSpace.Xyz,
            new(xyzConfig: new(destination.IfNone(Configuration.Xyz.WhitePoint))), ColourSpace.Xyz)
        * FromXyz;

    public Fin<Wacton.Unicolour.Temperature> Temperature(Vector3 rgb)
        => from _ in Fault.Unless(Vector3.Dot(Luminance, rgb) is > 0f and < float.PositiveInfinity, ImagingReason.Range, rgb)
           let correlated = new Unicolour(Configuration, ColourSpace.RgbLinear, rgb.X, rgb.Y, rgb.Z).Temperature
           from valid in Fault.Unless(correlated.IsValid, ImagingReason.Range, (rgb, correlated))
           select correlated;

    public static Matrix4x4 Columns(Func<Vector3, Vector3> image)
        => Matrix4x4.Create(image(Vector3.UnitX).AsVector4(), image(Vector3.UnitY).AsVector4(), image(Vector3.UnitZ).AsVector4(), Vector4.UnitW);

    internal static Matrix4x4 Columns(Configuration source, ColourSpace from, Configuration target, ColourSpace to)
        => Columns(basis => Vector(new Unicolour(source, from, basis.X, basis.Y, basis.Z).ConvertToConfiguration(target).GetRepresentation(to)));

    internal static Matrix4x4 Homogeneous(ReadOnlySpan<float> values, int columns)
        => Matrix4x4.Transpose(Matrix4x4.Create(
            new Vector4(new Vector3(values), columns is 4 ? values[3] : 0f),
            new Vector4(new Vector3(values[columns..]), columns is 4 ? values[7] : 0f),
            new Vector4(new Vector3(values[(2 * columns)..]), columns is 4 ? values[11] : 0f),
            Vector4.UnitW));

    internal static Vector3 Vector(ColourRepresentation value) {
        (double first, double second, double third) = value.Tuple;
        return new((float)first, (float)second, (float)third);
    }
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class GamutCompression {
    public static GamutCompression Reference { get; } = new(new Vector3(0.815f, 0.803f, 0.880f), new Vector3(1.147f, 1.264f, 1.312f), 1.2f);

    public Vector3 Threshold { get; }
    public Vector3 Limit { get; }
    public float Power { get; }

    public ColorTransform Within(Gamut working, Gamut target)
        => LutSpace.Of(ColorEncoding.Linear(target)).Around(ColorEncoding.Linear(working), new ColorTransform.GamutCompression(this));

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref Vector3 threshold, ref Vector3 limit, ref float power)
        => validationError =
            Vector3.AllWhereAllBitsSet(Vector3.GreaterThanOrEqual(threshold, Vector3.Zero) & Vector3.LessThan(threshold, Vector3.One) & Vector3.GreaterThan(limit, Vector3.One) & Vector3.IsFinite(limit))
            && power is > 0f and < float.PositiveInfinity
                ? null
                : Fault.Of(ImagingReason.Range, (threshold, limit, power));
}

public sealed record ReferenceGamutCompression(Option<Gamut> Target, GamutCompression Compression, bool ShowOutOfGamut = false)
    : IEffect<ReferenceGamutCompression>, IDomains<ReferenceGamutCompression> {
    public static ReferenceGamutCompression Default { get; } = new(None, GamutCompression.Reference);

    public static Seq<DomainRule<ReferenceGamutCompression>> Domains { get; } =
        [DomainRule.Of(static (ReferenceGamutCompression state) => state.Target, static _ => Gamut.Known)];

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => EffectResult.Graded(input, LutSpace.Of(new ColorEncoding(Target.IfNone(context.Working), new Transfer.Linear())).Around(
            context.Encoding, ShowOutOfGamut ? new ColorTransform.FixedFunction(FixedFunctionStyle.GamutCheck) : new ColorTransform.GamutCompression(Compression)));
}
