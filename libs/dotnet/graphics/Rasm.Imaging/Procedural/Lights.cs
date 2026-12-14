using System.Numerics;
using MathNet.Numerics.Distributions;
using MathNet.Numerics.Random;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record LightAnchor {
    public sealed record Screen(Vector2 Position) : LightAnchor;
    public sealed record Projected(Camera Camera, Vector4 Target) : LightAnchor;
}

public sealed record FlareHotspot(ColorRamp Colors, Option<float> Exposure, float Size, float Band);

public sealed record FlareStarburst(ColorRamp Colors, Option<float> Exposure, float Length, NoiseBasis Streaks, float Density, float Sharpness, float Shimmer);

public sealed record FlareBar(ColorRamp Colors, Option<float> Exposure, float Length, float Thickness, Angle Angle);

public sealed record FlareRing(ColorRamp Colors, Option<float> Exposure, float Radius, float Width, float Band, float Magnification);

public sealed record FlareGhosts(ColorRamp Colors, Option<float> Exposure, float Size, int Count, float First, float Last, float Variation, float Softness);

public abstract partial record ProceduralField {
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
        LightAnchor Anchor, PixelPass Light, Option<PixelPass> Occluders, Unicolour Tint, ColorEncoding Encoding, float Reach, float Jitter, float Gain, HashSeed Seed) : ProceduralField;
}
