using System.ComponentModel;
using System.Numerics;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class MeshShape : MeshHandle {
    private readonly int _corners;

    public (double X, double Y, double Z) Origin { get; }

    private MeshShape(nint shape, MeshBody body) : base(shape) => (_corners, Origin) = (body.Triangles.Length, body.Origin);

    private protected override void Destroy(nint value) => NativeMethods.mesh_shape_destroy((mesh_shape*)value);

    public static IO<Seq<MeshShape>> Prepared(Seq<MeshBody> bodies, Option<IProgress<double>> progress = default)
        => (from token in cancelToken
            from pinned in bodies.Map(static (body, index) => (Body: body, Index: index)).TraverseM(static row => use(IO.lift(row.Body.Pin()
                .MapFail(error => Fault.Contextualize(error, MeshReason.Invalid, nameof(MeshBody), row.Index))))).As()
            from shapes in IO.lift(() => {
                mesh_body[] stated = Rows<mesh_body>(pinned.Count);
                pinned.Map(static mesh => mesh.Body).AsSpan().CopyTo(stated);
                nint[] made = Rows<nint>(stated.Length);
                nuint refused = 0;
                nuint* at = &refused;
                return Watched(token, progress, (cancelled, share) => Checked(
                        NativeMethods.mesh_shapes_create(First(stated), (nuint)stated.Length, cancelled, share, at, (mesh_shape**)First(made)), nameof(MeshBody), (int)*at))
                    .Map(_ => bodies.Map((body, index) => new MeshShape(made[index], body)).Strict());
            }).MapFail(Absent)
            select shapes).Bracket();

    public Fin<(ReadOnlyMemory<mesh_edge> Edges, ReadOnlyMemory<uint> Sides)> Edges
        => Retained(shape => {
            mesh_edge* first = null;
            nuint count = 0;
            uint* sides = null;
            Fin<Unit> read = Checked(NativeMethods.mesh_shape_edges_read((mesh_shape*)shape, &first, &count, &sides), nameof(Edges));
            (mesh_edge[] edges, uint[] turns) = (new ReadOnlySpan<mesh_edge>(first, checked((int)count)).ToArray(), new ReadOnlySpan<uint>(sides, sides is null ? 0 : _corners).ToArray());
            return read.Map(_ => ((ReadOnlyMemory<mesh_edge>)edges, (ReadOnlyMemory<uint>)turns));
        });

    [Description("Lower left corners of the texture tiles the mapping of a material slot covers, by rising v and then u")]
    public Fin<ReadOnlyMemory<Vector2>> Tiles(uint slot = uint.MaxValue)
        => Retained(shape => Listed<Vector2>((rows, capacity, count) => NativeMethods.mesh_shape_tiles_read((mesh_shape*)shape, slot, rows, capacity, count), nameof(Tiles)));

    public IO<MeshAtlas> Atlas(mesh_raster raster)
        => IO.lift(() => Retained(shape => {
            mesh_raster stated = raster;
            mesh_atlas* made = null;
            mesh_atlas** atlas = &made;
            float pitch = 0f;
            float* spanned = &pitch;
            return Checked(NativeMethods.mesh_atlas_create((mesh_shape*)shape, &stated, spanned, atlas), raster).Map(_ => new MeshAtlas((nint)(*atlas), raster, *spanned));
        }));
}
