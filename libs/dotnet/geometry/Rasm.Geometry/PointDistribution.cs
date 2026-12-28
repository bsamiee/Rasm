using System.Numerics;

namespace Rasm.Geometry;

// --- [TYPES] ---------------------------------------------------------------------------

public delegate IO<Seq<(Vector2 Site, float Radius, Vector4 Draws)>> PointDistribution(float side, Vector2 center, float clearance, float contact);
