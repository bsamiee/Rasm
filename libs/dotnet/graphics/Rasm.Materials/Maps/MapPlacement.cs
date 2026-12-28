using Rasm.Imaging.Pixels;

namespace Rasm.Materials.Maps;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MapPlacement((WrapMode Across, WrapMode Down) Edges) {
    public sealed record Tile(Option<UnitsNet.Length> Width = default) : MapPlacement((WrapMode.Periodic, WrapMode.Periodic));

    public sealed record Unwrapped(Option<string> UvMap = default, Option<UnitsNet.Length> Pitch = default) : MapPlacement((WrapMode.Clamp, WrapMode.Clamp));

    public sealed record Constant : MapPlacement {
        internal Constant() : base((WrapMode.Clamp, WrapMode.Clamp)) { }
    }
}
