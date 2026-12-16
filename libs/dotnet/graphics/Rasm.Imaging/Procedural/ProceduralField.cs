using System.Globalization;
using System.Numerics;
using MathNet.Numerics.Distributions;
using MathNet.Numerics.Integration;
using MathNet.Numerics.Random;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record VaryingNumber(float Value, float Least = 0f, Option<PixelPass> Coverage = default);

public sealed record PointScatter(
    VaryingNumber Density, VaryingNumber Size, VaryingNumber Gain, float Spacing, float Evenness, float Growth, float Rise, int Levels, double Lifetime, double Time, float Fade, HashSeed Seed) {
    public Vector2 Travel { get; init; }
    public float Parallax { get; init; }
    public float Zoom { get; init; }
    public bool Flying { get; init; }
    public float Onset { get; init; } = 0.5f;

    public double Largest(int level) => Gaussian.Reach(Size) * double.Exp2(Growth * (double)level + double.Max(0d, Growth));
}

public sealed record FilmMark(float Likelihood, float White, HashSeed Seed);

public sealed record SpotMarks(FilmMark Mark, PointScatter Elements, float Softness);

[SmartEnum<string>]
public sealed partial class GradientKind {
    public static readonly GradientKind Linear = new("linear");
    public static readonly GradientKind Radial = new("radial");
    public static readonly GradientKind Angular = new("angular");
    public static readonly GradientKind Box = new("box");
}

public closed record LightAnchor {
    public sealed record Screen(Vector2 Position) : LightAnchor;
    public sealed record Projected(Camera Camera, Vector4 Target) : LightAnchor;
}

public sealed record FlareHotspot(RampTable Colors, Option<float> Exposure, float Size, float Band);

public sealed record FlareStarburst(RampTable Colors, Option<float> Exposure, float Length, NoiseBasis Streaks, float Density, float Sharpness, float Shimmer);

public sealed record FlareBar(RampTable Colors, Option<float> Exposure, float Length, float Thickness, Angle Angle);

public sealed record FlareRing(RampTable Colors, Option<float> Exposure, float Radius, float Width, float Band, float Magnification);

public sealed record FlareGhosts(RampTable Colors, Option<float> Exposure, float Size, int Count, float First, float Last, float Variation, float Softness);

public closed record ProceduralField {

    // --- [NOISE]

    public sealed record Normals(HashSeed Seed, Option<int> Lines) : ProceduralField;

    public sealed record Tiled(PixelPass Tile, Matrix3x2 Frame, Option<HashSeed> Seed) : ProceduralField;

    public sealed record Spectral(double Exponent, double Scale, double Density, HashSeed Seed) : ProceduralField;

    public sealed record Distance(DistanceField Field, Matrix3x2 Frame) : ProceduralField;

    public sealed record Focus(DistanceField Region, Matrix3x2 Frame, float Feather, int Power, float Cap) : ProceduralField;

    public sealed record ScatterCoverage(PointScatter Elements, float Softness) : ProceduralField;

    public sealed record Spread(PointSpread Function) : ProceduralField;

    public sealed record Surface(GlassSurface Glass, float Scale, float Time, HashSeed Seed) : ProceduralField;

    public sealed record Glyphs : ProceduralField {
        private Glyphs(Seq<string> elements, string font, double cell, int columns, PixelExtent extent)
            => (Elements, Font, Cell, Columns, Extent) = (elements, font, cell, columns, extent);

        public Seq<string> Elements { get; }
        public string Font { get; }
        public double Cell { get; }
        public int Columns { get; }
        public PixelExtent Extent { get; }
        public int Side => Extent.Width / Columns;

        [MethodShape]
        public static Fin<Glyphs> Validated(string characters, string font, double cell)
            => from sized in Fault.Unless(cell is > 0d and <= int.MaxValue, ImagingReason.Range, (characters, cell))
               let starts = StringInfo.ParseCombiningCharacters(characters)
               let glyphs = toSeq(starts.Zip(starts.Skip(1).Append(characters.Length), (start, end) => characters[start..end])).Strict()
               from distinct in Fault.Unless(
                   !glyphs.IsEmpty && glyphs.Distinct().Count == glyphs.Count
                   && glyphs.ForAll(static glyph => char.GetUnicodeCategory(glyph, 0) is not (UnicodeCategory.Control or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator)),
                   ImagingReason.Range, (characters, cell))
               let side = (int)double.Ceiling(cell)
               let columns = (int)double.Ceiling(double.Sqrt(glyphs.Count))
               let rows = 1 + (glyphs.Count - 1) / columns
               from atlas in PixelExtent.Validated(int.CreateSaturating((long)columns * side), int.CreateSaturating((long)rows * side))
               select new Glyphs(glyphs, font, cell, columns, atlas);
    }

    public sealed record Noise(NoiseSource Source, Matrix3x2 Frame, double Time, HashSeed Seed) : ProceduralField;

    public sealed record STMap(CoordinateMap Map, PixelExtent Source) : ProceduralField;

    public sealed record NoiseLayer(
        NoiseSource Source, NoiseBasis WarpBasis, float Warp, double Time, Matrix3x2 Frame, HashSeed Seed, RampTable Colors, Option<RampTable> Glow, ColorEncoding Encoding,
        Option<VortexField> Vortex, Option<FieldEnvelope> Envelope, Option<float> Extinction) : ProceduralField;

    // --- [GUIDES]

    public sealed record DepthMeters(PixelPass Distances, float Meters) : ProceduralField;

    public sealed record UnitNormals(PixelPass Sums) : ProceduralField;

    public sealed record SkyLikeness(PixelPass Input, Gamut Working) : ProceduralField;

    public sealed record SkySweep(PixelPass Mask, PixelPass Reached, int Axis) : ProceduralField;

    public sealed record Peaks(
        PixelPass Input, PixelPass Finest, PixelPass Fine, PixelPass Coarse, PixelPass Coarsest, PixelPass Brightest, float Stops, float Within, Gamut Working) : ProceduralField;

    // --- [ATMOSPHERE]

    public sealed record Fog(
        Projection Lens, PixelPass Depth, RampTable Colors, ColorEncoding Encoding, NoiseSource Source, float Variation, double Time, Matrix3x2 Frame, HashSeed Seed, Extinction Extinction, VaryingNumber Density)
        : ProceduralField;

    public sealed record Starfield(
        PointScatter Stars, RampTable StarColors, Vector2 Streak, float Flight, float Halo, float Spikes, int Points, float Twinkle, float TwinkleRate, NoiseSource Nebula,
        RampTable NebulaColors, float NebulaDensity, Option<float> NebulaExposure, float Dust, float SkyExposure, ColorEncoding Encoding, Matrix3x2 Frame, Matrix3x2 Shares) : ProceduralField;

    // --- [CELLS]

    public sealed record CellMeans(PixelPass Input) : ProceduralField;

    public sealed record MosaicCells(PixelPass Input, double Cell) : ProceduralField;

    public sealed record MosaicSites(PixelPass Input, float Pitch, NoiseBasis Sites, HashSeed Seed) : ProceduralField;

    public sealed record Halftone(
        PixelPass Input, HalftoneScreen Cyan, HalftoneScreen Magenta, HalftoneScreen Yellow, HalftoneScreen Key, double Pitch, float CrossOnset, SpotFunction Spot, Separation Separation,
        Unicolour Ink, Option<Unicolour> Paper, ColorEncoding Encoding) : ProceduralField;

    public sealed record GlyphTiles(
        PixelPass Input, Glyphs Atlas, GlyphColoring Coloring, float Saturation, float Jitter, Unicolour Text, Unicolour Background, ColorEncoding Encoding, HashSeed Seed) : ProceduralField;

    // --- [LIGHTS]

    public sealed record ReferenceScene(ReferenceLighting Lighting, int Seed) : ProceduralField {
        public Seq<Highlight> Highlights {
            get {
                Xoshiro256StarStar random = new(Seed, threadSafe: false);
                return Lighting.Highlights + toSeq(Range(0, Lighting.Dapples)).Map(_ => new Highlight(
                    new Vector2((float)ContinuousUniform.Sample(random, -1d, 1d), (float)ContinuousUniform.Sample(random, -1d, 1d)),
                    (float)ContinuousUniform.Sample(random, 8d, 22d), (float)ContinuousUniform.Sample(random, 0.3d, 0.8d), Lighting.Tint)).Strict();
            }
        }
    }

    public sealed record Flare(
        LightAnchor Anchor, Option<PixelPass> Occluders, FlareHotspot Hotspot, FlareStarburst Starburst, FlareBar Bar, FlareRing Ring, FlareGhosts Ghosts, Iris Aperture, float Fringe,
        Matrix3x2 Frame, HashSeed Field, HashSeed Draws, ColorEncoding Encoding) : ProceduralField;

    public sealed record Rays(
        LightAnchor Anchor, PixelPass Light, Option<PixelPass> Occluders, Unicolour Tint, ColorEncoding Encoding, float Reach, float Jitter, HashSeed Seed) : ProceduralField;

    // --- [PARTICLES]

    public sealed record Particles(
        PointScatter Elements, float Softness, Angle Heading, float Speed, NoiseBasis Wind, float Eddy, float Evolution, float Depth, float DepthVariation, float FocusPlane, Iris Aperture,
        float Fringe, double Shutter, float Fade, bool Covering, RampTable Colors, RampTable Coating, RampTable Glow, float Incandescence, float Twinkle, float TwinkleRate, float Turbulence,
        float Defocus, Option<float> Radiance, float Cooling, float Haze, Option<(PixelPass Depth, float Nearest)> Scene, GaussLegendreRule Integration, ColorEncoding Encoding)
        : ProceduralField {
        public const int Band = 16;

        public Vector2 Velocity => new Vector2(float.Cos((float)Heading.Radians), -float.Sin((float)Heading.Radians)) * Speed;

        public double Focal => double.Pow(Depth, -(double)FocusPlane);

        public Seq<Vector2> Nodes => toSeq(Integration.Abscissas.Zip(Integration.Weights, static (node, weight) => new Vector2((float)node, (float)weight)));

        public Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> Lattices(PixelExtent extent)
            => toSeq(Enumerable.Range(0, Elements.Levels)).Bind(layer => Lattice(layer, extent)).Strict();

        private Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> Lattice(int layer, PixelExtent extent) {
            (double middle, double spread) = ((layer + 0.5d) / Elements.Levels, DepthVariation / 2d / Elements.Levels);
            int strata = Speed * (double.Pow(Depth, spread - middle) - double.Pow(Depth, -(middle + spread))) is 0d ? 1 : 4;
            double cell = Elements.Spacing * double.Pow(Depth, -middle) * double.Sqrt(strata);
            return toSeq(Enumerable.Range(0, strata)).Map(stratum => strata is 1
                ? Stratum(cell, middle - spread, 2d * spread, extent)
                : Stratum(cell, middle - spread + (stratum + 0.5d) * 2d * spread / strata, 0d, extent));
        }

        private (Vector4 Window, Vector4 Travel, Vector4 Slice) Stratum(double cell, double low, double span, PixelExtent extent) {
            double side = extent.ShortSide;
            (double nearest, double farthest) = (double.Pow(Depth, -low), double.Pow(Depth, -(low + span)));
            double support = Aperture.Reach * (1d + Softness / (2d * Aperture.Circumradius)) * (Elements.Largest(0) * nearest + Defocus * double.Abs(double.MaxMagnitude(nearest - Focal, farthest - Focal)))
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
                (double travel, double swept) = (rate * nearest * Elements.Time, rate * nearest * Shutter);
                double shift = double.Floor(travel / cell);
                return (double.Ieee754Remainder(shift, 1 << 24), travel - shift * cell, double.Min(0d, -swept), double.Max(0d, -swept));
            }
        }
    }

    public sealed record FilmDamage(
        PixelPass Input, SpotMarks Specks, SpotMarks Dirt, SpotMarks Blotches, FilmMark Scratches, float ScratchCount, float ScratchWidth, float ScratchDrift, FilmMark Hairs, float HairCount,
        float HairWidth, float HairLength, float HairCurl, float HairDrift) : ProceduralField;

    public sealed record Flicker(PixelPass Input, float Depth, float Position, HashSeed Seed) : ProceduralField;

    // --- [PATTERNS]

    public sealed record RampGradient(RampTable Colors, ColorEncoding Encoding, GradientKind Kind, Matrix3x2 Frame, Vector2 Extent) : ProceduralField;

    public sealed record Stripes(RampTable Colors, ColorEncoding Encoding, WaveProfile Profile, Matrix3x2 Frame, Angle Bend, float Wavelength, float Start) : ProceduralField;

    public sealed record CornerColors(Unicolour TopLeft, Unicolour TopRight, Unicolour BottomRight, Unicolour BottomLeft, ColorEncoding Encoding) : ProceduralField;

    public sealed record Grid(GridPattern Pattern, BrickPattern Lattice, Matrix3x2 Frame, Unicolour Line, Unicolour Cell, Unicolour Alternate, ColorEncoding Encoding, HashSeed Seed) : ProceduralField;

    // --- [SHAPES]

    public sealed record ShapeLayer(
        PixelPass Distances, Matrix3x2 Frame, Unicolour Outline, Option<Unicolour> Fill, ColorEncoding Encoding, float Band, float OutlineOffset, float OutlineWidth, float Roughness, bool Inverted,
        HashSeed Seed) : ProceduralField;

    public sealed record Bolt(
        Matrix3x2 Frame, float Length, float Thickness, float Displacement, float Reach, Angle BranchAngle, float Taper, float Clock, int Depth, int Branches, HashSeed Seed) : ProceduralField {
        public const int Levels = (int)Bolt_limit.levels;
    }

    // --- [VIDEO]

    public sealed record GlitchOffsets(Vector2 Block, Vector2 Shift, float Jitter, VaryingNumber Density, float Tear, float TearPeriod, HashSeed Seed) : ProceduralField;

    public sealed record GlitchCorruption(PixelPass Planes, Vector2 Block, VaryingNumber Density, float Luma, float Chroma, HashSeed Seed) : ProceduralField;

    public sealed record VideoSync(
        int Lines, float Interlace, float Jitter, ImmutableArray<double> JitterTaps, float Wrinkle, float WrinkleBand, float Switching, float SwitchBand, float Crest, float Bounce, HashSeed Seed)
        : ProceduralField;
}
