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
    VaryingNumber Density, VaryingNumber Size, VaryingNumber Gain, float Spacing, float Evenness, float Growth, float Rise, int Levels,
    double Lifetime, double Time, float Fade, HashSeed Seed) {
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

public closed record ProceduralField {

    // --- [NOISE]

    public sealed record Normals(HashSeed Seed, Option<int> Lines) : ProceduralField;

    public sealed record Tiled(PixelPass Tile, Matrix3x2 Frame, Option<HashSeed> Seed) : ProceduralField;

    public sealed record Spectral(double Exponent, double Scale, double Density, HashSeed Seed) : ProceduralField;

    public sealed record Distance(DistanceField Field, Matrix3x2 Frame) : ProceduralField;

    public sealed record Focus(DistanceField Region, Matrix3x2 Frame, float Feather, int Power, float Cap) : ProceduralField;

    public sealed record ScatterCoverage(PointScatter Elements, float Softness) : ProceduralField;

    public sealed record Spread(PointSpread Function) : ProceduralField;

    public sealed record Surface(GlassSurface Glass, float Scale, HashSeed Seed, Option<PointScatter> Drops) : ProceduralField;

    public sealed record Glyphs : ProceduralField {
        private Glyphs(Seq<string> elements, Option<string> font, double cell, int columns, PixelExtent extent) => (Elements, Font, Cell, Columns, Extent) = (elements, font, cell, columns, extent);

        public Seq<string> Elements { get; }
        public Option<string> Font { get; }
        public double Cell { get; }
        public int Columns { get; }
        public PixelExtent Extent { get; }
        public int Side => Extent.Width / Columns;

        [MethodShape]
        public static Fin<Glyphs> Validated(string characters, double cell, Option<string> font = default)
            => from sized in Fault.Unless(cell is > 0d and <= int.MaxValue, ImagingReason.Range, (characters, cell))
               let starts = StringInfo.ParseCombiningCharacters(characters)
               let glyphs = toSeq(starts.Zip(starts.Skip(1).Append(characters.Length), (start, end) => characters[start..end])).Strict()
               from distinct in Fault.Unless(
                   !glyphs.IsEmpty && glyphs.Distinct().Count == glyphs.Count
                   && glyphs.ForAll(static glyph => char.GetUnicodeCategory(glyph, 0)
                       is not (UnicodeCategory.Control or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator)),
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
        Option<VortexField> Vortex, Option<FieldEnvelope> Envelope, Option<float> Extinction, float Contrast, Option<FieldEnvelope> Flame, float Lean, float Flicker,
        Vector2 Lighting, float Shadow, float Bank, Matrix3x2 Shares, Option<PointScatter> Sparks, Option<PointScatter> Leaks) : ProceduralField;

    // --- [GUIDES]

    public sealed record DepthMeters(PixelPass Distances, float Meters) : ProceduralField;

    public sealed record UnitNormals(PixelPass Sums) : ProceduralField;

    public sealed record SkyProfile(PixelPass Input, float Band = 0.14f) : ProceduralField;

    public sealed record SkyKey(PixelPass Input, PixelPass Profile) : ProceduralField;

    public sealed record LevelKey(PixelPass Input, EdgeSource Channel, LevelRange Levels, float Softness) : ProceduralField;

    public sealed record GeometryKey(PixelPass Guide, float Low, float High, Option<Vector3> Axis = default, Option<PixelPass> Depth = default) : ProceduralField;

    public sealed record Peaks(
        PixelPass Input, PixelPass Finest, PixelPass Fine, PixelPass Coarse, PixelPass Coarsest, PixelPass Brightest, float Stops, float Within, Gamut Working) : ProceduralField;

    // --- [ATMOSPHERE]

    public sealed record Fog(
        Projection Lens, PixelPass Depth, RampTable Colors, ColorEncoding Encoding, NoiseSource Source, float Variation, double Time, Matrix3x2 Frame,
        HashSeed Seed, Extinction Extinction, VaryingNumber Density, float Falloff, Vector3 Up, Vector3 Sun, float Glow, float Forward)
        : ProceduralField;

    public sealed record Starfield(
        PointScatter Stars, RampTable StarColors, Vector2 Streak, float Flight, float Halo, float Spikes, int Points, float Twinkle, float TwinkleRate, NoiseSource Nebula,
        RampTable NebulaColors, float NebulaDensity, Option<float> NebulaExposure, float Dust, float SkyExposure, ColorEncoding Encoding,
        Matrix3x2 Frame, Matrix3x2 Shares) : ProceduralField;

    // --- [CELLS]

    public sealed record CellMeans(PixelPass Input) : ProceduralField {
        public static Fin<PixelPass.Generated> Fit(PixelPass input, PixelExtent extent, double width, double height) {
            return from across in Count(extent.Width, width)
                   from down in Count(extent.Height, height)
                   from size in PixelExtent.Validated(across, down)
                   select new PixelPass.Generated(size, new CellMeans(input));

            static Fin<int> Count(int pixels, double pitch)
                => pitch switch {
                    > 0d => int.Clamp(int.CreateSaturating(double.Round(pixels / pitch, MidpointRounding.ToEven)), 1, pixels),
                    0d => pixels,
                    _ => Fault.Of(ImagingReason.Range, (pixels, pitch)),
                };
        }
    }

    public sealed record MosaicCells(PixelPass Input, double Cell, float Grout, float Bevel, Vector2 Light, Unicolour GroutColor, ColorEncoding Encoding) : ProceduralField;

    public sealed record MosaicSites(
        PixelPass Input, float Pitch, NoiseBasis Sites, HashSeed Seed, float Grout, float Bevel, Vector2 Light, Unicolour GroutColor, ColorEncoding Encoding) : ProceduralField;

    public sealed record Halftone(
        PixelPass Input, HalftoneScreen Cyan, HalftoneScreen Magenta, HalftoneScreen Yellow, HalftoneScreen Key,
        double Pitch, float CrossOnset, SpotFunction Spot, Separation Separation,
        Unicolour Ink, Option<Unicolour> Paper, ColorEncoding Encoding) : ProceduralField {
        public float DotGain { get; init; } = 0.06f;
        public float BlackReplacement { get; init; } = 1f;
        public float InkLimit { get; init; } = 3f;
        public float InkGamma { get; init; } = 1f;
        public Vector2 CenterOffset { get; init; }
    }

    public sealed record GlyphTiles(
        PixelPass Input, Glyphs Atlas, GlyphColoring Coloring, float Saturation, float Jitter, Unicolour Text,
        Unicolour Background, ColorEncoding Encoding, HashSeed Seed) : ProceduralField {
        public float FollowEdges { get; init; }
        public Option<float> Aspect { get; init; }
    }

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
        LightAnchor Anchor, Option<PixelPass> Occluders,
        RampTable HotspotColors, Option<float> HotspotExposure, float HotspotSize, float HotspotBand,
        RampTable StarburstColors, Option<float> StarburstExposure, float StarburstLength, NoiseBasis Streaks, float StarburstDensity, float StarburstSharpness, float Shimmer,
        RampTable BarColors, Option<float> BarExposure, float BarLength, float BarThickness, Angle BarAngle, float BarFalloff,
        RampTable RingColors, Option<float> RingExposure, float RingRadius, float RingWidth, float RingBand, float RingMagnification,
        RampTable GhostColors, Option<float> GhostExposure, float GhostSize, int GhostCount, float GhostFirst, float GhostLast,
        float GhostVariation, float GhostSoftness, float GhostSpacing,
        Iris Aperture, float Fringe, Matrix3x2 Frame, HashSeed Field, HashSeed Draws, ColorEncoding Encoding) : ProceduralField;

    public sealed record Rays(
        LightAnchor Anchor, PixelPass Light, Option<PixelPass> Occluders, Unicolour Tint, ColorEncoding Encoding, float Reach, float Jitter,
        float Falloff, int Samples, float Strength, HashSeed Seed) : ProceduralField;

    // --- [PARTICLES]

    public sealed record Particles(
        PointScatter Elements, float Softness, Vector2 Velocity, NoiseBasis Wind, float Eddy, float Evolution, float Depth, float DepthVariation, float FocusPlane,
        Iris Aperture, float Fringe, double Shutter, float Fade, bool Covering, RampTable Colors, RampTable Coating, RampTable Glow, float Incandescence,
        float Twinkle, float TwinkleRate, float Turbulence, float Defocus, Option<float> Radiance, float Cooling, float Haze, Option<(PixelPass Depth, float Nearest)> Scene,
        GaussLegendreRule Integration, ColorEncoding Encoding, Vector4 Emitter, float Launch, float Rim, float CatEye, float DropRange, float Gravity = 0f) : ProceduralField {
        public const int Band = 16;

        public double Focal => double.Pow(Depth, -(double)FocusPlane);

        public Seq<Vector2> Nodes => toSeq(Integration.Abscissas.Zip(Integration.Weights, static (node, weight) => new Vector2((float)node, (float)weight)));

        public Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> Lattices(PixelExtent extent) => toSeq(Enumerable.Range(0, Elements.Levels)).Bind(layer => Lattice(layer, extent)).Strict();

        private Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> Lattice(int layer, PixelExtent extent) {
            (double middle, double spread) = ((layer + 0.5d) / Elements.Levels, DepthVariation / 2d / Elements.Levels);
            int strata = Emitter.Z > 0f || (Velocity == Vector2.Zero && Gravity is 0f) || spread is 0d || Depth is 1f ? 1 : 4;
            double cell = Elements.Spacing * double.Pow(Depth, -middle) * double.Sqrt(strata);
            return toSeq(Enumerable.Range(0, strata)).Map(stratum => strata is 1
                ? Stratum(cell, middle - spread, 2d * spread, extent)
                : Stratum(cell, middle - spread + (stratum + 0.5d) * 2d * spread / strata, 0d, extent));
        }

        private (Vector4 Window, Vector4 Travel, Vector4 Slice) Stratum(double cell, double low, double span, PixelExtent extent) {
            double Start(double edge) => double.Floor(edge / cell) - 1d;
            double End(double edge) => double.Floor(edge / cell);
            return Emitter.Z > 0f
                ? (new Vector4((float)cell, (float)Start(Emitter.X - Emitter.Z), (float)(End(Emitter.X + Emitter.Z) - Start(Emitter.X - Emitter.Z) + 1d),
                        (float)(End(Emitter.Y + Emitter.Z) - Start(Emitter.Y - Emitter.Z) + 1d)),
                    Vector4.Zero, new Vector4(0f, (float)low, (float)span, 0f))
                : Framed();

            (Vector4 Window, Vector4 Travel, Vector4 Slice) Framed() {
                double side = extent.ShortSide;
                (double nearest, double farthest) = (double.Pow(Depth, -low), double.Pow(Depth, -(low + span)));
                double radius = Elements.Largest(0) * double.Max(1d, DropRange);
                double halo = Incandescence > 0f && Radiance.IsSome ? 2.6d : 1d;
                double support = Aperture.Reach * (1d + Softness / (2d * Aperture.Circumradius))
                    * (radius * nearest + Defocus * double.Abs(double.MaxMagnitude(nearest - Focal, farthest - Focal))) * halo + Turbulence * nearest;
                ((double Shift, double Offset, double Low, double High) across, (double Shift, double Offset, double Low, double High) down) =
                    (Travel(Velocity.X, 0d), Travel(Velocity.Y, Gravity));
                double left = Start(-extent.Width / 2d / side - support - across.Offset - across.High);
                double right = End(extent.Width / 2d / side + support - across.Offset - across.Low);
                double lines = double.Ceiling((Band / side + down.High - down.Low + 2d * support) / cell) + 2d;
                return (
                    new Vector4((float)cell, (float)left, (float)(right - left + 1d), (float)lines),
                    new Vector4((float)across.Shift, (float)down.Shift, (float)across.Offset, (float)down.Offset),
                    new Vector4((float)(support + down.Offset + down.High), (float)low, (float)span, 0f));

                (double Shift, double Offset, double Low, double High) Travel(double rate, double acceleration) {
                    (double travel, double swept) = (rate * nearest * Elements.Time, rate * nearest * Shutter);
                    double shift = double.Floor(travel / cell);
                    double end = -swept + 0.5d * acceleration * nearest * Shutter * Shutter;
                    double apex = acceleration is 0d ? 0d : double.Clamp(-rate / acceleration, -Shutter, 0d);
                    double peak = rate * nearest * apex + 0.5d * acceleration * nearest * apex * apex;
                    return (double.Ieee754Remainder(shift, 1 << 24), travel - shift * cell, double.Min(0d, double.Min(end, peak)), double.Max(0d, double.Max(end, peak)));
                }
            }
        }
    }

    // --- [PATTERNS]

    public sealed record RampGradient(RampTable Colors, ColorEncoding Encoding, GradientKind Kind, Matrix3x2 Frame, Vector2 Extent) : ProceduralField;

    public sealed record Stripes(RampTable Colors, ColorEncoding Encoding, WaveProfile Profile, Matrix3x2 Frame, Angle Bend,
        float Wavelength, float Start, float Duty, float Radial) : ProceduralField;

    public sealed record CornerColors(Unicolour TopLeft, Unicolour TopRight, Unicolour BottomRight, Unicolour BottomLeft, float Ease, ColorEncoding Encoding) : ProceduralField;

    public sealed record ColorFieldLayer(PixelPass Points, float Falloff, float Grain, float Hue, HashSeed Seed) : ProceduralField;

    public sealed record Grid(GridPattern Pattern, BrickPattern Lattice, Matrix3x2 Frame, Unicolour Line, Unicolour Cell,
        Unicolour Alternate, ColorEncoding Encoding, HashSeed Seed, float ColorSpread) : ProceduralField;

    // --- [SHAPES]

    public sealed record ShapeLayer(
        PixelPass Distances, Matrix3x2 Frame, Unicolour Outline, Option<Unicolour> Fill, ColorEncoding Encoding, float Band,
        float OutlineOffset, float OutlineWidth, float Roughness, bool Inverted,
        HashSeed Seed, float RoughnessFrequency, NoiseBasis EdgeNoise) : ProceduralField;

    public sealed record ShapeCopies(
        DistanceField Field, PointScatter Elements, float Radius, float Turn, float SizeSpread, Unicolour Outline, Option<Unicolour> Fill, ColorEncoding Encoding,
        float Band, float OutlineOffset, float OutlineWidth, float Roughness, bool Inverted, HashSeed Seed, float RoughnessFrequency, NoiseBasis EdgeNoise) : ProceduralField;

    public sealed record Bolt(
        Matrix3x2 Frame, float Length, float Thickness, float Displacement, float Reach, Angle BranchAngle, float Taper, float Clock, int Depth, int Branches, HashSeed Seed,
        float Roughness, float Chance, float GlowReach, Option<float> Glow) : ProceduralField {
        public const int Levels = (int)Bolt_limit.levels;
    }

    // --- [VIDEO]

    public sealed record GlitchOffsets(PointScatter Blocks, float Aspect, Vector2 Shift, float Jitter, float Tear, float TearPeriod) : ProceduralField;

    public sealed record GlitchCorruption(PixelPass Planes, PointScatter Blocks, float Aspect, float Luma, float Chroma, float Stops) : ProceduralField;

    public sealed record VideoSync(
        int Lines, float Interlace, float Jitter, ImmutableArray<double> JitterTaps, float Wrinkle, float WrinkleBand, float Switching,
        float SwitchBand, float Crest, float Bounce, HashSeed Seed, float HeadPeak)
        : ProceduralField;
}
