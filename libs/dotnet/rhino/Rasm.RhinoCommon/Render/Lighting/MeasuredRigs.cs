using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Files;
using UnitsNet;

namespace Rasm.RhinoCommon.Render.Lighting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MeasuredRigs {
    private static readonly float s_backlit = float.Log2(1.35f);

    extension(RigMatch match) {
        public IO<Seq<RigLight>> Arranged(FilePath photograph)
            => from pixels in ImageFile.Read(photograph.To())
               from bound in IO.lift(PixelExtent.Validated(256, 256))
               from renderer in MetalRenderer.Default
               let picture = Picture.Of(pixels, ColorEncoding.Linear(Gamut.StandardRgb))
               let small = new Picture.Filtered(picture, new ImageFilter.Scale(pixels.Size.Fitted(bound), Sampling.Linear))
               from measured in renderer.Measured((picture.Read(new Measurement.Lighting()), small.Read(new Measurement.Palette(match.Lamps)))
                   .Apply(static (light, palette) => (Light: light, Palette: palette)).As())
               from lights in IO.lift(match.Arranged(measured.Light, measured.Palette))
               select lights;

        public Fin<Seq<RigLight>> Arranged(MeasuredLighting reading, Palette palette) {
            (double turn, double rise) = (double.RadiansToDegrees(double.Atan2(reading.Direction.X, reading.Direction.Z)), double.RadiansToDegrees(double.Asin(double.Clamp(reading.Direction.Y, -1d, 1d))));
            RigEmitter panel = new RigEmitter.RectangularLight();
            Option<Fin<RigLight>> rim =
                from stops in match.Rim
                from color in reading.Rim
                where reading.Backlight >= s_backlit
                select match.Lit(nameof(RigMatch.Rim), panel, double.Ieee754Remainder(turn + 180d, 360d), rise, match.RimSize, stops + reading.Backlight, color);
            Seq<Fin<RigLight>> lamps = [
                match.Lit(nameof(RigMatch.Key), match.Key, turn, rise, match.Size, 0d, reading.Key),
                match.Lit(nameof(RigMatch.Fill), panel, -turn, 0d, match.FillSize, match.Fill.IfNone(-reading.Ratio), reading.Fill),
                .. rim.ToSeq(),
                .. palette.Colors.Skip(1).Map((color, index) => Accent(color.Place.IfNone(new Vector2(0.5f)), Gamut.StandardRgb.Linear(color.Color).AsVector3(), index + 1)),
            ];
            return (reading.Steepest > 0f ? lamps.Take(match.Lamps) + match.Sky(reading).ToSeq() : [match.Lit(nameof(RigMatch.Ambient), new RigEmitter.AmbientLight(), 0d, 0d, Angle.Zero, 0d, reading.Key)])
                .Traverse(static lamp => lamp).As();

            Fin<RigLight> Accent(Vector2 place, Vector3 light, int number)
                => match.Lit($"Accent{number}", panel, 90d * (2d * place.X - 1d), 90d * (1d - 2d * place.Y), match.RimSize, float.Log2(Peak(light) / Peak(reading.Key)), light);
        }

        private Option<Fin<RigLight>> Sky(MeasuredLighting reading)
            => from stops in match.Ambient
               let share = float.Log2(Peak(reading.Ambient) / Peak(reading.Key))
               where float.IsFinite(share)
               select match.Lit(nameof(RigMatch.Ambient), new RigEmitter.AmbientLight(), 0d, 0d, Angle.Zero, share + stops, reading.Ambient);

        private Fin<RigLight> Lit(string role, RigEmitter emitter, double azimuth, double elevation, Angle size, double stops, Vector3 color)
            => match.Filtered(color).Map(filter => new RigLight(role, role, emitter, Angle.FromDegrees(Quantities.Exact(azimuth)), Angle.FromDegrees(Quantities.Exact(elevation)),
                match.Distance, size, stops, filter, RigMatch.Falloff(emitter)));

        private Fin<ColorFilter> Filtered(Vector3 color) {
            float peak = Peak(color);
            Vector3 filter = Vector3.Max(Vector3.Zero, Vector3.Lerp(Vector3.One, peak > 0f ? color / peak * match.Tint : match.Tint, (float)match.ColorStrength));
            return ColorFilter.Validated(filter.X, filter.Y, filter.Z);
        }
    }

    private static float Peak(Vector3 color) => float.Max(color.X, float.Max(color.Y, color.Z));
}
