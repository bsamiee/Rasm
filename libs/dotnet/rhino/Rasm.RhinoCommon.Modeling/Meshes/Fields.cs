using System.Runtime.Versioning;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

public enum MeshVertexSpace { Vertex = 0, TopologyVertex = 1 }

public sealed record MeshVertexValues(MeshVertexSpace Space, Seq<double> Values, Option<double> TotalAngleDefect);

[SmartEnum<int>]
public sealed partial class MeshFieldKind {
    public static readonly MeshFieldKind Voronoi = new((int)rasm_rhino_mesh_field.voronoi, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind TopologyVoronoi = new((int)rasm_rhino_mesh_field.topology_voronoi, MeshVertexSpace.TopologyVertex);
    public static readonly MeshFieldKind Gaussian = new((int)rasm_rhino_mesh_field.gaussian, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind BoundaryGaussian = new((int)rasm_rhino_mesh_field.gaussian_boundary, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind DihedralMean = new((int)rasm_rhino_mesh_field.dihedral_mean, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind BoundaryDihedralMean = new((int)rasm_rhino_mesh_field.dihedral_mean_boundary, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind LaplacianMean = new((int)rasm_rhino_mesh_field.laplacian_mean, MeshVertexSpace.Vertex);

    public MeshVertexSpace Space { get; }

    [SupportedOSPlatform("macos")]
    public unsafe IO<MeshVertexValues> Read(Mesh mesh)
        => Read(mesh, Space, this == Gaussian, (source, values, total) => NativeMethods.rasm_rhino_modeling_mesh_field_read(source, (rasm_rhino_mesh_field)Key, values, total));

    [SupportedOSPlatform("macos")]
    public static unsafe IO<MeshVertexValues> Laplacian(Mesh mesh, Seq<double> topologyValues)
        => Read(mesh, MeshVertexSpace.TopologyVertex, hasTotalAngleDefect: false, (source, values, _) => {
            fixed (double* input = topologyValues.AsSpan())
                return NativeMethods.rasm_rhino_modeling_mesh_field_laplacian(source, input, (nuint)topologyValues.Count, values);
        });

    private delegate rasm_rhino_status Calculate(void* mesh, void* output, double* total);

    [SupportedOSPlatform("macos")]
    private static unsafe IO<MeshVertexValues> Read(Mesh mesh, MeshVertexSpace space, bool hasTotalAngleDefect, Calculate compute)
        => Native.WithGeometry([mesh], () => {
            using SimpleArrayDouble values = new();
            double total = default;
            rasm_rhino_status status = compute((void*)Interop.NativeGeometryConstPointer(mesh), (void*)values.NonConstPointer(), &total);
            Option<double> defect = hasTotalAngleDefect ? Some(total) : None;
            return status.ToFin(mesh.ObjectType, unit).Map(_ => new MeshVertexValues(space, toSeq(values.ToArray()), defect));
        });
}
