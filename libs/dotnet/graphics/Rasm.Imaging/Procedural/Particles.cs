using System.Numerics;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PointCells(ShortSideLength Spacing, float Density, float Size, float Variation, float Spread, float Softness) {
    public const float Randomness = 0.5f;
    public const float Largest = (1f - Randomness) / 2f;

    public bool IsEmpty => Size is 0f || Density is 0f;

    public double Reach => (double)(float)Spacing * Size * Largest;
}

public sealed record FilmMark(float Likelihood, float White, HashSeed Seed);

public sealed record SpotMarks(FilmMark Mark, PointCells Cells);

public abstract partial record ProceduralField {
    public sealed record Particles(
        PointCells Cells, int Layers, Angle Heading, float Speed, NoiseBasis Wind, float Eddy, float Evolution, float Depth, float DepthVariation, float FocusPlane, Iris Aperture,
        float Fringe, double Shutter, float Fade, bool Covering, ColorRamp Colors, ColorRamp Coating, ColorRamp Glow, float Incandescence, float Twinkle, float TwinkleRate, float Turbulence,
        float Defocus, Option<float> Radiance, double Time, HashSeed Seed, GaussLegendreRule Integration, ColorEncoding Encoding) : ProceduralField {
        public const int Band = 16;
        private const int Strata = 4;
        private const double Period = 1 << 24;

        public Vector2 Velocity {
            get {
                (float sin, float cos) = float.SinCos((float)Heading.Radians);
                return new Vector2(Speed * cos, -Speed * sin);
            }
        }

        public double Focal => double.Pow(Depth, -(double)FocusPlane);

        public Seq<Vector2> Nodes => toSeq(Enumerable.Range(0, Integration.Order)).Map(node => new Vector2((float)Integration.GetAbscissa(node), (float)Integration.GetWeight(node)));

        public Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> Lattices(PixelExtent extent) => toSeq(Enumerable.Range(0, Layers)).Bind(layer => Lattice(layer, extent)).Strict();

        private Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> Lattice(int layer, PixelExtent extent) {
            (double middle, double spread) = ((layer + 0.5d) / Layers, DepthVariation / 2d / Layers);
            int strata = Speed * (double.Pow(Depth, spread - middle) - double.Pow(Depth, -(middle + spread))) is 0d ? 1 : Strata;
            double cell = (float)Cells.Spacing * double.Pow(Depth, -middle) * double.Sqrt(strata);
            return toSeq(Enumerable.Range(0, strata)).Map(stratum => strata is 1
                ? Stratum(cell, middle - spread, 2d * spread, extent)
                : Stratum(cell, middle - spread + (stratum + 0.5d) * 2d * spread / strata, 0d, extent));
        }

        private (Vector4 Window, Vector4 Travel, Vector4 Slice) Stratum(double cell, double low, double span, PixelExtent extent) {
            double side = extent.ShortSide;
            (double nearest, double farthest) = (double.Pow(Depth, -low), double.Pow(Depth, -(low + span)));
            double support = Aperture.Reach * (1d + Cells.Softness / (2d * Aperture.Circumradius)) * (Cells.Reach * nearest + Defocus * double.Abs(double.MaxMagnitude(nearest - Focal, farthest - Focal)))
                + Turbulence * double.Max(nearest, farthest);
            ((double Shift, double Offset, double Low, double High) across, (double Shift, double Offset, double Low, double High) down) = (Travel(Velocity.X), Travel(Velocity.Y));
            double left = double.Floor((-extent.Width / 2d / side - support - across.Offset - across.High) / cell) - 1d;
            double right = double.Floor((extent.Width / 2d / side + support - across.Offset - across.Low) / cell);
            double lines = double.Ceiling((Band / side + down.High - down.Low + 2d * support) / cell) + 2d;
            return (
                new Vector4((float)cell, (float)left, (float)(right - left + 1d), (float)lines),
                new Vector4((float)across.Shift, (float)down.Shift, (float)across.Offset, (float)down.Offset),
                new Vector4((float)(support + down.Offset + down.High), (float)low, (float)span, 0f));

            (double Shift, double Offset, double Low, double High) Travel(double rate) {
                (double travel, double swept) = (rate * nearest * Time, rate * nearest * Shutter);
                double shift = double.Floor(travel / cell);
                return (double.Ieee754Remainder(shift, Period), travel - shift * cell, double.Min(0d, -swept), double.Max(0d, -swept));
            }
        }
    }

    public sealed record FilmDamage(
        PixelPass Input, SpotMarks Specks, SpotMarks Dirt, SpotMarks Blotches, FilmMark Scratches, float ScratchCount, float ScratchWidth, float ScratchDrift, FilmMark Hairs, float HairCount,
        float HairWidth, float HairLength, float HairCurl, float HairDrift) : ProceduralField;

    public sealed record Flicker(PixelPass Input, float Depth, float Position, HashSeed Seed) : ProceduralField;
}
