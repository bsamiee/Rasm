using System.Numerics;
using System.Numerics.Tensors;
using MathNet.Numerics.Interpolation;
using nietras.SeparatedValues;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StandardObserver {
    private static readonly HashMap<Observer, string> s_resources = [
        (Observer.Degree2, "CIE_xyz_1931_2deg.csv"),
        (Observer.Degree10, "CIE_xyz_1964_10deg.csv"),
    ];

    private static readonly Func<string, Fin<Arr<(float Wavelength, Vector3 Matching)>>> s_spectra = memoUnsafe(static (string resource) =>
        Optional(typeof(StandardObserver).Assembly.GetManifestResourceStream(resource)).ToFin(Fault.Of(ImagingReason.Missing, resource))
            .Bind(stream => Try.lift<Arr<(float Wavelength, Vector3 Matching)>>(() => {
                using Stream owned = stream;
                using SepReader reader = Sep.Reader(static options => options with { HasHeader = false, DisableColCountCheck = true }).From(owned);
                return [.. toSeq(reader.Enumerate(static row => row.ColCount is 4
                    ? Some((row[0].Parse<float>(), new Vector3(row[1].Parse<float>(), row[2].Parse<float>(), float.MaxNumber(row[3].Parse<float>(), 0f))))
                    : None)).Somes()];
            }).Run().MapFail(cause => Fault.Of(ImagingReason.Malformed, resource, inner: cause))));

    public static Seq<Illuminant> Illuminants { get; } = [
        Illuminant.A, At("B", new(0.34842d, 0.35161d)), Illuminant.C, Illuminant.D50, Illuminant.D55, Illuminant.D65, Illuminant.D75,
        At("D93", new Unicolour(9300d, Locus.Daylight).Chromaticity), Illuminant.E, At("F1", new(0.3131d, 0.3371d)), Illuminant.F2,
        At("F3", new(0.4091d, 0.3941d)), At("F4", new(0.4402d, 0.4031d)), At("F5", new(0.3138d, 0.3452d)), At("F6", new(0.3779d, 0.3882d)), Illuminant.F7,
        At("F8", new(0.3458d, 0.3586d)), At("F9", new(0.3741d, 0.3727d)), At("F10", new(0.3458d, 0.3588d)), Illuminant.F11, At("F12", new(0.437d, 0.4042d)),
        At("LED-B1", new(0.456d, 0.4078d)), At("LED-B2", new(0.4357d, 0.4012d)), At("LED-B3", new(0.3756d, 0.3723d)), At("LED-B4", new(0.3422d, 0.3502d)),
        At("LED-B5", new(0.3118d, 0.3236d)), At("LED-BH1", new(0.4474d, 0.4066d)), At("LED-RGB1", new(0.4557d, 0.4211d)), At("LED-V1", new(0.4548d, 0.4044d)),
        At("LED-V2", new(0.3781d, 0.3775d)),
    ];

    public static Fin<Arr<(float Wavelength, Vector3 Matching)>> Matching(Gamut working)
        => working.Configuration.Xyz.Observer.ColorMatching.Map(rows => rows.Map(row => (row.Wavelength, Vector3.Transform(row.Matching, working.FromXyz))));

    public static Fin<Arr<(float Wavelength, Vector3 Weight)>> Bands(Gamut working, Func<float, float> light, float shortest, float longest, int count)
        => from _ in Fault.Unless(count > 0 && longest > shortest, ImagingReason.Range, (shortest, longest, count))
           from rows in working.Configuration.Xyz.Observer.ColorMatching
           let width = (longest - shortest) / count
           from resolved in Fault.Unless(rows.Count > 1 && width >= rows[1].Wavelength - rows[0].Wavelength, ImagingReason.Range, (shortest, longest, count))
           let bands = Range(0, count).ToSeq().Map(band => rows
               .Filter(row => (int)float.Floor((row.Wavelength - shortest) / width) == band)
               .Fold(Vector3.Zero, (sum, row) => sum + row.Matching * light(row.Wavelength))).Strict()
           let total = bands.Fold(Vector3.Zero, static (sum, band) => sum + band)
           from lit in Fault.Unless(Vector3.GreaterThanAll(total, Vector3.Zero), ImagingReason.Degenerate, (shortest, longest, count))
           let balance = Vector3.Transform(Vector3.One, working.ToXyz) / total
           select toArray(bands.Index().Select(band => (shortest + (band.Index + 0.5f) * width, Vector3.Transform(band.Item * balance, working.FromXyz))));

    public static Fin<Arr<float>> Sampled(Arr<(float Wavelength, float Value)> measured, float shortest, float interval, int count)
        => from known in Fault.Unless(measured.Count > 2 && count > 0 && interval > 0f, ImagingReason.Range, (measured.Count, shortest, interval, count))
           let spline = CubicSpline.InterpolatePchip(measured.Map(static row => (double)row.Wavelength), measured.Map(static row => (double)row.Value))
           let ends = (First: measured.Min(static row => row.Wavelength), Last: measured.Max(static row => row.Wavelength))
           select toArray(Enumerable.Range(0, count).Select(row => (float)spline.Interpolate(float.Clamp(shortest + row * interval, ends.First, ends.Last))));

    extension(Observer observer) {
        public Fin<Arr<(float Wavelength, Vector3 Matching)>> ColorMatching => s_resources.Find(observer).ToFin(Fault.Of(ImagingReason.Missing, observer.Name)).Bind(s_spectra);

        public Fin<Arr<Vector3>> Sampled(float shortest, float interval, int count)
            => from rows in observer.ColorMatching
               from x in StandardObserver.Sampled(rows.Map(static row => (row.Wavelength, row.Matching.X)), shortest, interval, count)
               from y in StandardObserver.Sampled(rows.Map(static row => (row.Wavelength, row.Matching.Y)), shortest, interval, count)
               from z in StandardObserver.Sampled(rows.Map(static row => (row.Wavelength, row.Matching.Z)), shortest, interval, count)
               select toArray(Enumerable.Range(0, count).Select(row => new Vector3(x[row], y[row], z[row])));

        public Fin<Arr<Vector2>> Locus
            => s_resources.Find(observer).Match(
                Some: resource => s_spectra(resource).Map(static Arr<Vector2> (rows) => [.. toSeq(rows).Choose(static row =>
                    Vector3.Sum(row.Matching) is > 0f and var total ? Some(new Vector2(row.Matching.X, row.Matching.Y) / total) : None)]),
                None: () => Try.lift<Arr<Vector2>>(() => {
                    Configuration equalEnergy = new(xyzConfig: new XyzConfiguration(Illuminant.E, observer));
                    return [.. Cmf.RequiredWavelengths
                        .Select(wavelength => new Unicolour(equalEnergy, new Spd(wavelength, interval: 0, 1d)).Chromaticity)
                        .Where(static xy => double.IsFinite(xy.X) && double.IsFinite(xy.Y))
                        .Select(static xy => new Vector2((float)xy.X, (float)xy.Y))];
                }).Run().MapFail(cause => Fault.Of(ImagingReason.Missing, observer.Name, inner: cause)));
    }

    extension(Wacton.Unicolour.Temperature temperature) {
        public WhitePoint WhitePoint {
            get {
                (double x, double y) = new Unicolour(Configuration.Default, temperature).Chromaticity;
                return new WhitePoint(x, y);
            }
        }

        public Unicolour Emission(Gamut gamut) {
            RgbLinear rgb = new Unicolour(gamut.Configuration, temperature).RgbLinear;
            double peak = double.Abs(TensorPrimitives.MaxMagnitude([rgb.R, rgb.G, rgb.B]));
            return new(gamut.Configuration, new Unicolour(gamut.Configuration, ColourSpace.RgbLinear, rgb.R / peak, rgb.G / peak, rgb.B / peak).MapToRgbGamut().Chromaticity);
        }
    }

    extension(WhitePoint white) {
        public Wacton.Unicolour.Temperature Temperature => new Unicolour(white.Chromaticity).Temperature;
    }

    private static Illuminant At(string name, Chromaticity xy) => new(new WhitePoint(xy.X, xy.Y), $"Illuminant {name}");
}
