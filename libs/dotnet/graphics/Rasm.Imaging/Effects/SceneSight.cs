using System.ComponentModel;
using System.Numerics;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A look at a scene from beside its camera, whose depth tells what stands before each place, as a roof stands before the ground for the rain")]
public sealed record SceneSight([property: Description("Place it is seen from in the world in meters, or with a last number of 0 the direction toward that, far away")] Vector4 From) {
    [Description("Looks through glass, as light does and rain does not")] public bool Clear { get; init; }
}
