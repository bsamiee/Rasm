using System.Numerics;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SceneLights(Option<Vector4> Sun, HashMap<Guid, Vector4> Lights);
