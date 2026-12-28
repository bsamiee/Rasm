using System.ComponentModel;
using System.Numerics;

namespace Rasm.Geometry;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Sites in a square. The distance between two sites is at least clearance plus contact times their combined radii. Draws are uniform shares for choices at each site")]
public delegate IO<Seq<(Vector2 Site, float Radius, Vector4 Draws)>> PointDistribution(float side, Vector2 center, float clearance, float contact);
