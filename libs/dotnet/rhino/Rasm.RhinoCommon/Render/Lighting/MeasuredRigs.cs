using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Files;
using UnitsNet;

namespace Rasm.RhinoCommon.Render.Lighting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MeasuredRigs {
    private static readonly double s_solarWidth = double.DegreesToRadians(0.533d);

    extension(RigMatch match) {
        public IO<Seq<RigLight>> Arranged(FilePath photograph)
            => from pixels in ImageFile.Read(photograph.To())
               from bound in IO.lift(PixelExtent.Validated(256, 256))
               from renderer in MetalRenderer.Default
               from reading in renderer.Measured(Picture.Of(pixels, ColorEncoding.Linear(Gamut.StandardRgb))
                   .Read(new Measurement.Lighting(Gamut.StandardRgb, pixels.Size.Fitted(bound), match.Lamps)))
               from lights in IO.lift(match.Arranged(reading))
               select lights;

        public Fin<Seq<RigLight>> Arranged(MeasuredLighting reading) {
            (double turn, double rise) = (90d * reading.Direction.X, 90d * reading.Direction.Y);
            double hardness = reading.Hardness;
            Angle width = Angle.FromRadians(Quantities.Exact(double.Max(s_solarWidth, 2d * double.Atan2(match.Softness * float.Max(0f, reading.Ratio), hardness))));
            RigEmitter panel = new RigEmitter.RectangularLight();
            Seq<Fin<RigLight>> lamps = [
                match.Lit(nameof(RigMatch.Key), match.Key, turn, rise, width, 0d, reading.KeyColor),
                match.Lit(nameof(RigMatch.Fill), panel, -turn, 0d, match.FillSize, match.Fill.IfNone(-reading.Ratio), reading.FillColor),
                .. match.Rim.Filter(_ => reading.Backlit).Map(stops => match.Lit(nameof(RigMatch.Rim), panel, double.Ieee754Remainder(turn + 180d, 360d), rise, width, stops, reading.KeyColor)).ToSeq(),
                .. reading.Clusters.Skip(1).Map((entry, index) => match.Lit($"Accent{index + 1}", panel, 90d * (2d * entry.Position.X - 1d), 90d * (1d - 2d * entry.Position.Y), width,
                    float.Log2(Peak(entry.Color) / Peak(reading.KeyColor)), entry.Color)),
            ];
            return (hardness > 0d ? lamps.Take(match.Lamps) + match.Sky(reading).ToSeq() : [match.Lit(nameof(RigMatch.Ambient), new RigEmitter.AmbientLight(), 0d, 0d, Angle.Zero, 0d, reading.KeyColor)])
                .Traverse(static lamp => lamp).As();
        }

        private Option<Fin<RigLight>> Sky(MeasuredLighting reading)
            => from stops in match.Ambient
               let share = float.Log2(Peak(reading.AmbientColor) / Peak(reading.KeyColor))
               where float.IsFinite(share)
               select match.Lit(nameof(RigMatch.Ambient), new RigEmitter.AmbientLight(), 0d, 0d, Angle.Zero, share + stops, reading.AmbientColor);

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
