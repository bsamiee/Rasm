using System.ComponentModel;
using Rasm.Imaging.Patterns;
using UnitsNet;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Enhancement : ProceduralField {
    [Description("Share of the light that comes from the air in front of each surface")]
    public sealed record Veil(Picture Distances, float Density) : Enhancement;
}
