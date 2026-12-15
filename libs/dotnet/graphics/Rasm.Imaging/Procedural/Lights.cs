using System.Numerics;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

public closed record LightAnchor {
    public sealed record Screen(Vector2 Position) : LightAnchor;
    public sealed record Projected(Camera Camera, Vector4 Target) : LightAnchor;
}

public sealed record FlareHotspot(RampTable Colors, Option<float> Exposure, float Size, float Band);

public sealed record FlareStarburst(RampTable Colors, Option<float> Exposure, float Length, NoiseBasis Streaks, float Density, float Sharpness, float Shimmer);

public sealed record FlareBar(RampTable Colors, Option<float> Exposure, float Length, float Thickness, Angle Angle);

public sealed record FlareRing(RampTable Colors, Option<float> Exposure, float Radius, float Width, float Band, float Magnification);

public sealed record FlareGhosts(RampTable Colors, Option<float> Exposure, float Size, int Count, float First, float Last, float Variation, float Softness);
