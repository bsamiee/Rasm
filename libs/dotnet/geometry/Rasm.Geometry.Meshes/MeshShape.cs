using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using static Rasm.Geometry.Meshes.MeshCalls;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class MeshShape : IDisposable {
    private readonly NativeResource _shape;
    private readonly int _corners;

    public (double X, double Y, double Z) Origin { get; }

    private MeshShape(nint shape, MeshBody body) => (_shape, _corners, Origin) = (
        new NativeResource(shape, static address => NativeMethods.mesh_shape_destroy((mesh_shape*)address)), body.Triangles.Length, body.Origin);

    public void Dispose() => _shape.Dispose();

    internal IO<nint> Held => use(() => {
        bool held = false;
        _shape.DangerousAddRef(ref held);
        return _shape.DangerousGetHandle();
    }, _ => IO.lift(_shape.DangerousRelease));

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
                return NativeCall.Watched(token, progress.ValueUnsafe(), (cancelled, share) => Checked(
                        NativeMethods.mesh_shapes_create(First(stated), (nuint)stated.Length, cancelled, share, at, (mesh_shape**)First(made)), nameof(MeshBody), (int)*at))
                    .Map(_ => bodies.Map((body, index) => new MeshShape(made[index], body)).Strict());
            }).MapFail(Absent)
            select shapes).Bracket();

    [Description("Edges between places, and the three edges of each triangle, from each corner to the next")]
    public IO<(ReadOnlyMemory<mesh_edge> Edges, ReadOnlyMemory<uint> Sides)> Edges
        => from token in cancelToken
           from read in IO.lift(() => _shape.Retained(shape => NativeCall.Watched(token, progress: null, (cancelled, share) => {
               mesh_edge* first = null;
               nuint count = 0;
               uint* sides = null;
               Fin<Unit> found = Checked(NativeMethods.mesh_shape_edges_read((mesh_shape*)shape, cancelled, share, &first, &count, &sides), nameof(Edges));
               (mesh_edge[] edges, uint[] turns) = (new ReadOnlySpan<mesh_edge>(first, checked((int)count)).ToArray(), new ReadOnlySpan<uint>(sides, sides is null ? 0 : _corners).ToArray());
               return found.Map(_ => ((ReadOnlyMemory<mesh_edge>)edges, (ReadOnlyMemory<uint>)turns));
           })))
           select read;

    [Description("Lower left corners of the texture tiles the mapping of a material slot covers, by rising v and then u")]
    public Fin<ReadOnlyMemory<Vector2>> Tiles(uint slot = uint.MaxValue)
        => _shape.Retained(shape => Listed<Vector2>((rows, capacity, count) => NativeMethods.mesh_shape_tiles_read((mesh_shape*)shape, slot, rows, capacity, count), nameof(Tiles)));

    public IO<MeshAtlas> Atlas(mesh_raster raster, Option<IProgress<double>> progress = default)
        => from token in cancelToken
           from laid in IO.lift(() => _shape.Retained(shape => NativeCall.Watched(token, progress.ValueUnsafe(), (cancelled, share) => {
               mesh_raster stated = raster;
               mesh_atlas* made = null;
               mesh_atlas** atlas = &made;
               float pitch = 0f;
               float* spanned = &pitch;
               return Checked(NativeMethods.mesh_atlas_create((mesh_shape*)shape, &stated, cancelled, share, spanned, atlas), raster).Map(_ => new MeshAtlas((nint)(*atlas), raster, *spanned));
           })))
           select laid;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class MeshCalls {
    internal delegate mesh_status Listing<T>(T* rows, nuint capacity, nuint* count) where T : unmanaged;

    public static T[] Rows<T>(int count) where T : unmanaged => GC.AllocateUninitializedArray<T>(count, pinned: true);

    public static T* First<T>(T[] pinned) where T : unmanaged => (T*)Marshal.UnsafeAddrOfPinnedArrayElement(pinned, 0);

    public static Fin<Unit> Checked(mesh_status status, object subject, Option<int> index = default)
        => status switch {
            mesh_status.done => unit,
            mesh_status.cancelled => Errors.Cancelled,
            mesh_status.invalid => Fault.Of(MeshReason.Invalid, subject, index),
            mesh_status.missing => Fault.Of(MeshReason.Missing, subject),
            mesh_status.out_of_memory => Fault.Of(MeshReason.OutOfMemory, subject),
            mesh_status.failed or mesh_status.unsupported => Fault.Of(MeshReason.Failed, subject),
        };

    public static Fin<ReadOnlyMemory<T>> Listed<T>(Listing<T> call, object subject) where T : unmanaged {
        nuint[] count = Rows<nuint>(1);
        return Checked(call(null, 0, First(count)), subject).Bind(_ => {
            T[] rows = Rows<T>(checked((int)count[0]));
            return Checked(call(First(rows), (nuint)rows.Length, First(count)), subject).Map(_ => (ReadOnlyMemory<T>)rows);
        });
    }

    public static Error Absent(Error error)
        => error.HasException<DllNotFoundException>() ? Fault.Of(MeshReason.Missing, typeof(NativeMethods), inner: error) : error;
}
