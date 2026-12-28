using System.Globalization;
using System.Numerics;
using System.Text.Json;
using MathNet.Numerics.Distributions;
using MathNet.Numerics.Integration;
using MathNet.Numerics.Random;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects.Atmosphere;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Procedural;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record VaryingNumber(float Value, float Least = 0f, Option<PixelPass> Coverage = default) {
    public bool IsVarying => Coverage.IsSome && Value is not 0f && Least is not 1f;

    public float Magnitude => float.Abs(IsVarying ? float.MaxMagnitude(Value, Value * Least) : Value);
}

[SmartEnum<string>]
public sealed partial class GradientKind {
    public static readonly GradientKind Linear = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Linear)));
    public static readonly GradientKind Radial = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Radial)));
    public static readonly GradientKind Angular = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Angular)));
    public static readonly GradientKind Box = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Box)));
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

    public sealed record NoiseMask(int Frames = 1, Noise_mask_domain_code Domain = Noise_mask_domain_code.uniform, uint Seed = 0u) : ProceduralField {
        public float Deviation { get; init; } = 1.9f;
        public float Persistence { get; init; } = 1.9f;
    }

    public sealed record Noise(NoiseSource Source, Matrix3x2 Frame, double Time, HashSeed Seed, float FourthCoordinate = 0f) : ProceduralField;

    public sealed record DensityLayer(
        NoiseSource Source, NoiseBasis WarpBasis, float Warp, double Time, Matrix3x2 Frame, HashSeed Seed, RampTable Colors, Option<RampTable> Glow, ColorEncoding Encoding,
        Option<VortexField> Vortex, Option<FieldEnvelope> Envelope, Option<float> Extinction, float Contrast, Vector2 Lighting, float Shadow,
        float Lit, float Risen, float Level, float Bank) : ProceduralField;

    public sealed record Flame(FlameShape Shape, RampTable Glow, ColorEncoding Encoding, Matrix3x2 Frame, HashSeed Seed, float Lean, float Climb, float Churn) : ProceduralField;

    public sealed record Embers(
        PointScatter Sparks, EmberStyle Style, RampTable Glow, ColorEncoding Encoding, Matrix3x2 Frame, Matrix3x2 Shares, Option<FlameShape> Plume, float Lean) : ProceduralField;

    // --- [GUIDES]

    public sealed record DepthMeters(PixelPass Distances, float Meters) : ProceduralField;

    public sealed record UnitNormals(PixelPass Sums) : ProceduralField;

    // --- [ATMOSPHERE]

    public sealed record AirTable(shader_sky_air Air, AirTableKind Kind) : ProceduralField;

    public sealed record ClearSky(shader_sky_air Air, Camera Camera, float Limb) : ProceduralField;

    public sealed record CloudDeck(metal_cloud_layer Clouds, shader_sky_air Air, Camera Camera, PixelPass Depth, int Cells) : ProceduralField;

    public sealed record AirLayer(shader_sky_air Air, Option<metal_cloud_layer> Clouds, Camera Camera, PixelPass Depth, int Cells) : ProceduralField;

    public sealed record Slice(PixelPass Table, int Index) : ProceduralField;

    public sealed record SkyProfile(PixelPass Input, float Band = 0.14f, Option<PixelPass> Matte = default) : ProceduralField;

    public sealed record SkyKey(PixelPass Input, PixelPass Profile, float ReachRetention = 0.8f, Option<PixelPass> Matte = default) : ProceduralField;

    public sealed record LevelKey(PixelPass Input, EdgeSource Channel, LevelRange Levels, float Softness) : ProceduralField;

    public sealed record GeometryKey(PixelPass Guide, float Low, float High, Option<Vector3> Axis = default, Option<PixelPass> Depth = default) : ProceduralField;

    public sealed record Peaks(
        PixelPass Input, PixelPass Finest, PixelPass Fine, PixelPass Coarse, PixelPass Coarsest, PixelPass Brightest, float Stops, float Within, Gamut Working) : ProceduralField;

    // --- [OPTICS]

    public sealed record Spread(PointSpread Function) : ProceduralField;

    public sealed record Surface(GlassSurface Glass, float Scale, HashSeed Seed, Option<PointScatter> Drops) : ProceduralField;

    public sealed record STMap(CoordinateMap Map, PixelExtent Source) : ProceduralField {
        public bool Open { get; init; }
        public bool Normalized { get; init; } = true;
    }

    // --- [ATMOSPHERE]

    public sealed record Fog(
        Projection Lens, PixelPass Depth, RampTable Colors, ColorEncoding Encoding, NoiseSource Source, float Variation, double Time, Matrix3x2 Frame,
        HashSeed Seed, Extinction Extinction, VaryingNumber Density, float Falloff, Vector3 Up, Vector3 Sun, float Glow, float Forward)
        : ProceduralField;

    public sealed record Starfield(
        Effects.Atmosphere.Starfield Settings, PointPopulation Stars, RampTable StarColors, Option<PixelPass> Instrument, RampTable NebulaColors,
        Option<PixelPass> NebulaMask, Option<PixelPass> DustMask, ColorEncoding Encoding, Matrix3x2 Frame, Matrix3x2 Shares) : ProceduralField;

    public sealed record InstrumentSpread(StarInstrument Instrument) : ProceduralField;

    public sealed record InstrumentReach(PixelPass Instrument) : ProceduralField;

    // --- [CELLS]

    public sealed record Glyphs : ProceduralField {
        public Seq<string> Elements { get; }
        public Option<string> Font { get; }
        public double Cell { get; }
        public int Columns { get; }
        public PixelExtent Extent { get; }

        private Glyphs(Seq<string> elements, Option<string> font, double cell, int columns, PixelExtent extent) => (Elements, Font, Cell, Columns, Extent) = (elements, font, cell, columns, extent);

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

    public sealed record CellMeans(PixelPass Input) : ProceduralField {
        public static Fin<PixelPass.Generated> Fit(PixelPass input, PixelExtent extent, double width, double height) {
            return from pitch in Fault.Unless(width >= 0d && height >= 0d, ImagingReason.Range, (width, height))
                   from size in PixelExtent.Validated(Count(extent.Width, width), Count(extent.Height, height))
                   select new PixelPass.Generated(size, new CellMeans(input));

            static int Count(int pixels, double pitch) => pitch is 0d ? pixels : int.Clamp(int.CreateSaturating(double.Round(pixels / pitch, MidpointRounding.ToEven)), 1, pixels);
        }
    }

    public sealed record MosaicCells(PixelPass Input, double Cell, float Grout, float Bevel, Vector2 Light, Unicolour GroutColor, ColorEncoding Encoding) : ProceduralField;

    public sealed record MosaicSites(
        PixelPass Input, float Pitch, NoiseBasis Sites, HashSeed Seed, float Grout, float Bevel, Vector2 Light, Unicolour GroutColor, ColorEncoding Encoding) : ProceduralField;

    public sealed record GlyphTiles(
        PixelPass Input, Glyphs Atlas, GlyphColoring Coloring, float Saturation, float Jitter, Unicolour Text,
        Unicolour Background, ColorEncoding Encoding, HashSeed Seed, float FollowEdges = 0f, Option<float> Aspect = default) : ProceduralField;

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
        Option<(RampTable Colors, float Stops)> Hotspot, float HotspotSize, float HotspotBand,
        Option<(RampTable Colors, float Stops)> Starburst, float StarburstLength, NoiseBasis Streaks, float StarburstDensity, float StarburstSharpness, float Shimmer,
        Option<(RampTable Colors, float Stops)> Bar, float BarLength, float BarThickness, Angle BarAngle, float BarFalloff,
        Option<(RampTable Colors, float Stops)> Ring, float RingRadius, float RingWidth, float RingBand, float RingMagnification,
        Option<(RampTable Colors, float Stops)> Ghosts, float GhostSize, int GhostCount, float GhostFirst, float GhostLast,
        float GhostVariation, float GhostSoftness, float GhostSpacing,
        Iris Aperture, float Fringe, Matrix3x2 Frame, HashSeed Field, HashSeed Draws, ColorEncoding Encoding) : ProceduralField {
        public Option<ShortSideLength> OcclusionRadius { get; init; }
    }

    public sealed record Rays(
        LightAnchor Anchor, PixelPass Light, Option<PixelPass> Occluders, Unicolour Tint, ColorEncoding Encoding, float Reach, float Jitter,
        float Falloff, int Samples, float Strength, HashSeed Seed) : ProceduralField;

    // --- [PARTICLES]

    public sealed record ScatterCoverage(PointScatter Elements, float Softness) : ProceduralField;

    public sealed record FilmTable(FilmProcess Process, Gamut Working) : ProceduralField;

    public sealed record FlickerStops(float Depth, float Position, Octaves Flutter, HashSeed Seed) : ProceduralField;

    public sealed record ScatterSites(uint Seed, Relaxation Relaxation) : ProceduralField;

    public sealed record PopulationLayer(
        PointPopulation Points, Matrix3x2 Frame, Matrix3x2 Shares, RampTable Colors, ColorEncoding Encoding, Option<DistanceField> Outline = default, float Radius = 1f,
        float Softness = 0f, float Thinness = 0f, float Additivity = 0f, float Crowding = 0f) : ProceduralField;

    public sealed record Particles(
        PointScatter Elements, float Softness, Vector2 Velocity, NoiseBasis Wind, float Eddy, float Evolution, float Depth, float DepthVariation, float FocusPlane,
        Iris Aperture, float Fringe, double Shutter, float Fade, bool Covering, RampTable Colors, RampTable Coating, RampTable Glow, float Incandescence,
        float Twinkle, float TwinkleRate, float Turbulence, float Defocus, Option<float> Radiance, float Cooling, float Haze, Option<(PixelPass Depth, float Nearest)> Scene,
        GaussLegendreRule Integration, ColorEncoding Encoding, Vector4 Emitter, float Launch, float Rim, float CatEye, float DropRange, float Gravity = 0f) : ProceduralField {

        public double Focal => double.Pow(Depth, -(double)FocusPlane);

        public Seq<Vector2> Nodes => Integration.On(0d, 1d).Samples;

        public Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> Lattices(PixelExtent extent, int band) {
            double spread = DepthVariation / 2d / Elements.Places.Levels;
            int strata = Emitter.Z > 0f || (Velocity == Vector2.Zero && Gravity is 0f) || spread is 0d || Depth is 1f ? 1 : 4;
            double side = extent.ShortSide;
            double pixel = 1d / side;
            double radius = Elements.Largest(0) * double.Max(1d, DropRange);
            double focal = Focal;
            return toSeq(Range(0, Elements.Places.Levels)).Bind(layer => {
                double middle = (layer + 0.5d) / Elements.Places.Levels;
                double cell = Elements.Places.Spacing * double.Pow(Depth, -middle) * double.Sqrt(strata);
                double low = middle - spread;
                return strata switch {
                    1 when Emitter.Z > 0f => Seq(Emitted(cell, low)),
                    1 => Seq(Stratum(cell, low, 2d * spread)),
                    _ => toSeq(Range(0, strata)).Map(index => Stratum(cell, low + (index + 0.5d) * 2d * spread / strata, 0d)),
                };
            }).Strict();

            static (double First, double Count) Cells(double cell, double low, double high) {
                double first = double.Floor(low / cell) - 1d;
                return (first, double.Floor(high / cell) - first + 1d);
            }

            (Vector4 Window, Vector4 Travel, Vector4 Slice) Emitted(double cell, double low) {
                (double left, double columns) = Cells(cell, Emitter.X - Emitter.Z, Emitter.X + Emitter.Z);
                double rows = Cells(cell, Emitter.Y - Emitter.Z, Emitter.Y + Emitter.Z).Count;
                return (new Vector4((float)cell, (float)left, (float)columns, (float)rows), Vector4.Zero, new Vector4(0f, (float)low, (float)(2d * spread), 0f));
            }

            (Vector4 Window, Vector4 Travel, Vector4 Slice) Stratum(double cell, double low, double span) {
                double nearest = double.Pow(Depth, -low);
                double farthest = span is 0d ? nearest : double.Pow(Depth, -(low + span));
                double scale = double.Max(nearest, farthest);
                double blur = Defocus * double.Abs(double.MaxMagnitude(nearest - focal, farthest - focal));
                double optical = radius * scale + blur;
                (double across, double down) = Aperture.Footprint(optical, double.Max(pixel, Softness * optical));
                double tent = pixel / 2d;
                double halo = Incandescence > 0f && Radiance.Exists(static stops => float.Exp2(stops) > 0f) ? 2.55d * double.Max(optical, tent) : 0d;
                double minimumReach = double.Max(halo, tent);
                double drift = Eddy > 0f ? double.Abs(Turbulence) * scale : 0d;
                double supportX = double.Max(across, minimumReach) + drift;
                double supportY = double.Max(down, minimumReach) + drift;
                (double shiftX, double offsetX, double minX, double maxX) = Travel(Velocity.X, 0d);
                (double shiftY, double offsetY, double minY, double maxY) = Travel(Velocity.Y, Gravity);
                double halfWidth = extent.Width / 2d / side + supportX;
                (double left, double columns) = Cells(cell, -halfWidth - offsetX - maxX, halfWidth - offsetX - minX);
                double lines = double.Ceiling((band / side + maxY - minY + 2d * supportY) / cell) + 2d;
                return (
                    new Vector4((float)cell, (float)left, (float)columns, (float)lines),
                    new Vector4((float)shiftX, (float)shiftY, (float)offsetX, (float)offsetY),
                    new Vector4((float)(supportY + offsetY + maxY), (float)low, (float)span, 0f));

                (double Shift, double Offset, double Low, double High) Travel(double rate, double acceleration) {
                    double velocity = rate * nearest;
                    double travel = velocity * Elements.Time;
                    double shift = double.Floor(travel / cell);
                    double offset = double.FusedMultiplyAdd(-shift, cell, travel) + double.FusedMultiplyAdd(velocity, Elements.Time, -travel);
                    double At(double time) => scale * time * (rate + 0.5d * acceleration * time);
                    double end = At(-Shutter);
                    double peak = acceleration is 0d ? 0d : At(double.Clamp(-rate / acceleration, -Shutter, 0d));
                    return (double.Ieee754Remainder(shift, 1 << 24), offset, double.Min(0d, double.Min(end, peak)), double.Max(0d, double.Max(end, peak)));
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

    public sealed record Distance(DistanceField Field, Matrix3x2 Frame) : ProceduralField;

    public sealed record Focus(DistanceField Region, Matrix3x2 Frame, float Feather, int Power, float Cap) : ProceduralField;

    public sealed record ShapeLayer(
        PixelPass Distances, Matrix3x2 Frame, Unicolour Outline, Option<Unicolour> Fill, ColorEncoding Encoding, float Band,
        float OutlineOffset, float OutlineWidth, float Roughness, bool Inverted,
        HashSeed Seed, float RoughnessFrequency, NoiseBasis EdgeNoise) : ProceduralField;

    public sealed record ShapeCopies(
        DistanceField Field, PointScatter Elements, float Radius, float Turn, float SizeSpread, float Thinness, Unicolour Outline, Option<Unicolour> Fill, ColorEncoding Encoding,
        float Band, float OutlineOffset, float OutlineWidth, float Roughness, bool Inverted, HashSeed Seed, float RoughnessFrequency, NoiseBasis EdgeNoise) : ProceduralField;

    public sealed record Bolt(
        Matrix3x2 Frame, float Length, float Thickness, float Displacement, float Reach, Angle BranchAngle, float Taper, float Clock, int Depth, int Branches, HashSeed Seed,
        float Roughness, float Chance, float GlowReach, Option<float> Glow) : ProceduralField {
        public const int Levels = (int)Bolt_limit.levels;
    }

    // --- [VIDEO]

    public sealed record DamagedSignal(PixelPass Codes, PointScatter Blocks, float Aspect, float Band, float Strip, WrapMode Wrap, Vector3 Luminance) : ProceduralField {
        public Vector2 Shift { get; init; }
        public Vector2 Freeze { get; init; }
        public Vector2 Heading { get; init; } = Vector2.UnitX;
        public Vector2 Split { get; init; }
        public Vector3 Lean { get; init; }
        public Vector3 Follow { get; init; } = Vector3.One;
        public float Snap { get; init; }
        public float Tear { get; init; }
        public float Drift { get; init; }
        public float Torn { get; init; }
        public float Ragged { get; init; }
        public float Jitter { get; init; }
        public float Smear { get; init; }
        public float Luma { get; init; }
        public float Chroma { get; init; }
        public float Stops { get; init; }
    }

    public sealed record VideoReception(PixelPass Picture, Video_path Path) : ProceduralField {
        public Option<PixelPass> Following { get; init; }
        public Seq<PixelPass> Drives { get; init; }
        public Option<PixelPass> Shown { get; init; }
    }

    public sealed record DisplayResponse(PixelPass Picture, Display_response Response = default, Option<PixelPass> Prior = default) : ProceduralField;

    public sealed record DisplayWear(PixelPass Picture, Display_screen Screen, Display_wear Wear, Option<PixelPass> Prior = default) : ProceduralField;

    public sealed record DisplayFace(PixelPass Picture, DisplayMachine Machine, Display_view View, Option<PixelPass> Prior = default) : ProceduralField {
        public Option<PixelPass> Dose { get; init; }
        public Option<PixelPass> Wall { get; init; }
        public Option<PixelPass> Tile { get; init; }
    }
}

[SmartEnum]
public sealed partial class AirTableKind {
    public static readonly AirTableKind Depths = new(256, 96);
    public static readonly AirTableKind Scattering = new(48, 32);
    public static readonly AirTableKind Radiance = new(192, 160);

    public int Width { get; }
    public int Height { get; }
}
