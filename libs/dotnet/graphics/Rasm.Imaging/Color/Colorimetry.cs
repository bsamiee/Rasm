using System.Numerics;
using System.Numerics.Tensors;
using nietras.SeparatedValues;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StandardObserver {
    private static readonly FrozenDictionary<Observer, Spectrum> s_spectra = Seq((Observer.Degree2, "CIE_xyz_1931_2deg.csv"), (Observer.Degree10, "CIE_xyz_1964_10deg.csv"))
        .ToFrozenDictionary(static row => row.Item1, static row => Spectrum.Read(row.Item2));

    public static Seq<Illuminant> Illuminants { get; } = [
        Illuminant.A, At("B", new(0.34842d, 0.35161d)), Illuminant.C, Illuminant.D50, Illuminant.D55, Illuminant.D65, Illuminant.D75,
        At("D93", new Unicolour(9300d, Locus.Daylight).Chromaticity), Illuminant.E, At("F1", new(0.3131d, 0.3371d)), Illuminant.F2,
        At("F3", new(0.4091d, 0.3941d)), At("F4", new(0.4402d, 0.4031d)), At("F5", new(0.3138d, 0.3452d)), At("F6", new(0.3779d, 0.3882d)), Illuminant.F7,
        At("F8", new(0.3458d, 0.3586d)), At("F9", new(0.3741d, 0.3727d)), At("F10", new(0.3458d, 0.3588d)), Illuminant.F11, At("F12", new(0.437d, 0.4042d)),
        At("LED-B1", new(0.456d, 0.4078d)), At("LED-B2", new(0.4357d, 0.4012d)), At("LED-B3", new(0.3756d, 0.3723d)), At("LED-B4", new(0.3422d, 0.3502d)),
        At("LED-B5", new(0.3118d, 0.3236d)), At("LED-BH1", new(0.4474d, 0.4066d)), At("LED-RGB1", new(0.4557d, 0.4211d)), At("LED-V1", new(0.4548d, 0.4044d)), At("LED-V2", new(0.3781d, 0.3775d)),
    ];

    public static Fin<Arr<(float Wavelength, Vector3 Matching)>> Matching(Gamut working)
        => Found(working.Configuration.Xyz.Observer).Map(spectrum => spectrum.Rows.Map(row => (row.Wavelength, Vector3.Transform(row.Matching, working.FromXyz))));

    extension(Observer observer) {
        public Fin<Arr<Vector2>> Locus => Found(observer).Map(static spectrum => spectrum.Locus);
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

    private static Fin<Spectrum> Found(Observer observer) => s_spectra.TryGetValue(observer, out Spectrum? spectrum) ? spectrum : Fault.Of(ImagingReason.Missing, observer.Name);

    private static Illuminant At(string name, Chromaticity xy) => new(new WhitePoint(xy.X, xy.Y), $"Illuminant {name}");

    private sealed record Spectrum(Arr<(float Wavelength, Vector3 Matching)> Rows, Arr<Vector2> Locus) {
        public static Spectrum Read(string resource) {
            using SepReader reader = Sep.Reader(static options => options with { HasHeader = false, DisableColCountCheck = true })
                .From(typeof(Spectrum).Assembly.GetManifestResourceStream(resource) ?? throw new FileNotFoundException(resource));
            (float Wavelength, Vector3 Matching)[] rows = [.. toSeq(reader.Enumerate(static row => row.ColCount is 4
                ? Some((Wavelength: row[0].Parse<float>(), Matching: new Vector3((float)row[1].Parse<double>(), (float)row[2].Parse<double>(), (float)double.MaxNumber(row[3].Parse<double>(), 0d))))
                : None)).Somes()];
            return new(
                [.. rows],
                [.. rows.Select(static row => (row.Matching, Sum: Vector3.Dot(row.Matching, Vector3.One))).Where(static row => row.Sum > 0f).Select(static row => new Vector2(row.Matching.X, row.Matching.Y) / row.Sum)]);
        }
    }
}
