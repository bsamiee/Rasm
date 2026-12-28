using System.Numerics;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SceneSight(Vector4 From) {
    public bool Clear { get; init; }
}
