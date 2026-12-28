using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LAMPS]

public sealed partial record StudioLamp {
    [Description("Color of its light through its gel, linear Rec.709")]
    public Vector3 Light => StudioColor.Of(Temperature, Gel);

    [Description("Whether a cone holds its light in")]
    public bool Coned => Beam.Radians < 6.2831d;
}

public sealed partial record StudioCard {
    internal StudioCard Turned(UnitsNet.Angle turn) => this with { Azimuth = StudioAngle.Of((double)Azimuth.Radians + (double)turn.Radians) };
}

public sealed partial record StudioSky {
    [Description("Color of its light, linear Rec.709")]
    public Vector3 Light => StudioColor.Of(Temperature, Gel);
}

// --- [RIGS]

public sealed partial record StudioDay {
    private const double ClearHaze = 0.084d;
    private const double WhiteAirMass = 1.74d;

    private static readonly Vector3 s_sky = new(0.625f, 1f, 1.61f);

    [Description("The sun and its sky around a subject, exposed for a card that faces the sun. Through more air the sun loses blue and gains red")]
    public StudioRig Rig {
        get {
            double height = double.Sin((double)Elevation.Radians);
            double air = 1d / (height + 0.50572d * double.Pow((double)Elevation.Degrees + 6.07995d, -1.6364d));
            double clear = 127_500d * double.Exp(-0.21d * air);
            double sun = clear * double.Exp((ClearHaze - Haze) * air);
            double sky = 800d + 15_500d * double.Sqrt(height) + 0.78d * (clear - sun) * height;
            float path = (float)double.Max(air - WhiteAirMass, 0d);
            return new() {
                Illuminance = UnitsNet.Illuminance.FromLux(sun),
                Sky = StudioSky.Even with { Level = (float)(sky / sun), Gel = Even(s_sky) },
                Lamps = [StudioLamp.Sun with { Azimuth = Azimuth, Elevation = Elevation, Gel = Even(new(float.Exp(0.0495f * path), 1f, float.Exp(-0.15f * path))) }],
                Cards = [],
            };

            static Gel Even(Vector3 color) => Gel.Of(color / Vector3.Dot(Gamut.StandardRgb.Luminance, color));
        }
    }
}

public sealed partial record RigMatch {
    private static readonly float s_backlit = float.Log2(1.35f);

    [Description("The rig of a photograph, for any renderer to measure")]
    public Reading<StudioRig> Arranged(PixelFrame photograph) {
        Picture picture = Picture.Of(photograph, ColorEncoding.LinearSrgb);
        Picture small = new Picture.Filtered(picture, new ImageFilter.Scale(photograph.Size.Fitted(PixelExtent.Validated(256, 256).ThrowIfFail()), Sampling.Linear));
        return (picture.Read(new Measurement.Lighting()), small.Read(new Measurement.Palette(Count))).Apply((light, palette) => Arranged(light, palette)).As();
    }

    [Description("The accents take the colors of the palette past the widest, and a lamp in a role no picture tells stands as stated. A picture whose light changes nowhere gives even light alone")]
    public StudioRig Arranged(MeasuredLighting reading, Palette palette) {
        (float turn, float rise) = (float.Atan2(reading.Direction.X, reading.Direction.Z), float.Asin(float.Clamp(reading.Direction.Y, -1f, 1f)));
        float key = Peak(reading.Key);
        if (reading.Steepest <= 0f)
            return Rig with { Lamps = [], Sky = StudioSky.Even with { Gel = Filtered(reading.Key) } };

        UnitsNet.Angle stated = Rig.Lamps.Find(static lamp => lamp.Role is StudioRole.Key).Map(static lamp => lamp.Azimuth).IfNone(UnitsNet.Angle.Zero);
        return Rig with {
            Lamps = Rig.Lamps.Bind(Followed).Take(Count).Strict(),
            Cards = Rig.Cards.Map(card => card.Turned(StudioAngle.Of(turn - (double)stated.Radians))).Strict(),
            Sky = Rig.Sky with { Level = key > 0f ? Rig.Sky.Level * Peak(reading.Ambient) / key : 0f, Gel = Filtered(reading.Ambient) },
        };

        Seq<StudioLamp> Followed(StudioLamp lamp)
            => lamp.Role switch {
                StudioRole.Key => [Lit(lamp, turn, rise, 0f, reading.Key)],
                StudioRole.Fill => [Lit(lamp, -turn, 0f, KeepsFill ? 0f : -reading.Ratio, reading.Fill)],
                StudioRole.Rim => reading.Rim.Filter(_ => reading.Backlight >= s_backlit).Map(color => Lit(lamp, turn + float.Pi, rise, reading.Backlight, color)).ToSeq(),
                StudioRole.Accent => palette.Colors.Skip(1).Choose(entry => Accent(lamp, entry.Place.IfNone(new Vector2(0.5f)), Gamut.StandardRgb.Linear(entry.Color).AsVector3())),
                StudioRole.Top => [lamp],
            };

        Option<StudioLamp> Accent(StudioLamp lamp, Vector2 place, Vector3 light)
            => Some(float.Log2(Peak(light) / key)).Filter(float.IsFinite)
                .Map(stops => Lit(lamp, float.Pi * (place.X - 0.5f), float.Pi * (0.5f - place.Y), stops, light));
    }

    private StudioLamp Lit(StudioLamp lamp, float azimuth, float elevation, float stops, Vector3 color)
        => lamp with { Azimuth = StudioAngle.Of(azimuth), Elevation = UnitsNet.Angle.FromRadians(elevation), Stops = lamp.Stops + stops, Gel = Filtered(color) };

    private Gel Filtered(Vector3 color) {
        float peak = Peak(color);
        Vector3 tint = Gamut.StandardRgb.Linear(Tint).AsVector3();
        return Gel.Of(Vector3.Max(Vector3.Zero, Vector3.Lerp(Vector3.One, peak > 0f ? color / peak * tint : tint, ColorStrength)));
    }

    private static float Peak(Vector3 color) => float.Max(color.X, float.Max(color.Y, color.Z));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class StudioColor {
    internal static Vector3 Of(UnitsNet.Temperature body, Gel gel)
        => body.Kelvins > 0d ? gel.Light * Gamut.StandardRgb.Linear(new Wacton.Unicolour.Temperature((double)body.Kelvins).Emission(Gamut.StandardRgb)).AsVector3() : gel.Light;
}

file static class StudioAngle {
    [Description("Direction around the subject, within half a turn of the camera to either side")]
    internal static UnitsNet.Angle Of(double turn) => UnitsNet.Angle.FromRadians(double.Ieee754Remainder(turn, double.Tau));
}
