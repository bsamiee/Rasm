using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MeshManifold {
    public sealed record NonManifold : MeshManifold;

    public sealed record Open(bool IsOriented) : MeshManifold;

    public sealed record Closed : MeshManifold;

    public sealed record Solid(bool Outward) : MeshManifold;

    public static IO<MeshManifold> Of(Mesh mesh)
        => Calls.OnGeometry([mesh], IO.lift(MeshManifold () => {
            bool manifold = mesh.IsManifold(topologicalTest: true, out bool oriented, out bool boundary);
            using VolumeMassProperties? mass = manifold && oriented && !boundary
                ? VolumeMassProperties.Compute(mesh, volume: true, firstMoments: false, secondMoments: false, productMoments: false)
                : null;
            return (manifold, boundary, mass?.Volume) switch {
                (false, _, _) => new NonManifold(),
                (_, true, _) => new Open(oriented),
                (_, _, > 0d) => new Solid(Outward: true),
                (_, _, < 0d) => new Solid(Outward: false),
                _ => new Closed(),
            };
        }));
}
