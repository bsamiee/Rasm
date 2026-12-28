using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Patterns;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Shading : ProceduralField {
    public sealed record Occlusion(Camera Camera, Picture PositionMap, Option<Picture> NormalMap, Picture Input, AmbientOcclusion Settings, uint Period) : Shading;
    public sealed record Shadow(Camera Camera, Picture PositionMap, Option<Picture> NormalMap, Picture Input, Vector3 Sun, SunShadow Settings, uint Period) : Shading;
}
