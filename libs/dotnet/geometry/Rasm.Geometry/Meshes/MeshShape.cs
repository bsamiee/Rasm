using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.Traversals;
using static Rasm.Geometry.Meshes.MeshCalls;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class MeshShape : IDisposable {
    private readonly NativeResource _shape;
    private readonly int _corners;

    public (double X, double Y, double Z) Origin { get; }

    private MeshShape(nint shape, MeshBody body) {
        _shape = new(shape, static address => NativeMethods.mesh_shape_destroy((mesh_shape*)address));
        _corners = body.Triangles.Length;
        Origin = body.Origin;
    }

    internal IO<nint> Held => use(_shape.Counted, static held => IO.lift(held.DangerousRelease)).Map(static held => held.DangerousGetHandle());

    public static IO<Seq<MeshShape>> Prepared(Seq<MeshBody> bodies, Option<IProgress<double>> progress = default)
        => (from loaded in Loaded
            from token in cancelToken
            from pinned in bodies.Map(static (body, index) => (Body: body, Index: index)).MapM(static row => use(IO.lift(row.Body.Pin()
                .MapFail(error => Fault.Contextualize(error, MeshReason.Invalid, nameof(MeshBody), row.Index)))))
            from shapes in IO.lift(() => {
                mesh_body[] stated = Rows(pinned.Map(static mesh => mesh.Body));
                nint[] made = Rows<nint>(stated.Length);
                nuint refused = 0;
                nuint* at = &refused;
                return NativeCall.Watched(progress.ValueUnsafe(), (cancelled, share) => Checked(
                        NativeMethods.mesh_shapes_create(First(stated), (nuint)stated.Length, cancelled, share, at, (mesh_shape**)First(made)), nameof(MeshBody), (int)*at), token)
                    .Map(_ => bodies.Map((body, index) => new MeshShape(made[index], body)).Strict());
            })
            select shapes).Bracket();

    public IO<(ReadOnlyMemory<mesh_edge> Edges, ReadOnlyMemory<uint> Sides)> Edges(Option<IProgress<double>> progress = default)
        => _shape.Walked(progress, (shape, cancelled, share) => {
            mesh_edge** first = stackalloc mesh_edge*[1];
            nuint* count = stackalloc nuint[1];
            uint** sides = stackalloc uint*[1];
            return Checked(NativeMethods.mesh_shape_edges_read((mesh_shape*)shape, cancelled, share, first, count, sides), nameof(Edges))
                .Map(_ => ((ReadOnlyMemory<mesh_edge>)new ReadOnlySpan<mesh_edge>(*first, (int)*count).ToArray(),
                    (ReadOnlyMemory<uint>)new ReadOnlySpan<uint>(*sides, *sides is null ? 0 : _corners).ToArray()));
        });

    public IO<ReadOnlyMemory<Vector3>> Areas(Option<IProgress<double>> progress = default)
        => _shape.Walked(progress, (shape, cancelled, share) => {
            Vector3[] areas = Rows<Vector3>(_corners / 3);
            return Checked(NativeMethods.mesh_shape_areas_read((mesh_shape*)shape, cancelled, share, First(areas)), nameof(Areas)).Map(_ => (ReadOnlyMemory<Vector3>)areas);
        });

    public Fin<ReadOnlyMemory<Vector2>> Tiles(Option<uint> slot = default)
        => _shape.Retained(shape => Listed<Vector2>(nameof(Tiles), (rows, capacity, count) => NativeMethods.mesh_shape_tiles_read((mesh_shape*)shape, slot.IfNone(uint.MaxValue), rows, capacity, count)));

    public IO<MeshAtlas> Atlas(Size size, int reach = 0, Option<uint> slot = default, Vector2 corner = default, Option<IProgress<double>> progress = default)
        => _shape.Walked(progress, (shape, cancelled, share) => {
            float* pitch = stackalloc float[1];
            return Fault.Unless(size is { Width: > 0, Height: > 0 } && reach >= 0, MeshReason.Invalid, (size, reach))
                .Bind(_ => Made(size, atlas => new MeshAtlas(atlas, size, UnitsNet.Length.FromMeters(*pitch)), made => {
                    mesh_raster stated = new() { slot = slot.IfNone(uint.MaxValue), corner = corner, width = (uint)size.Width, height = (uint)size.Height, reach = (uint)reach };
                    return NativeMethods.mesh_atlas_create((mesh_shape*)shape, &stated, cancelled, share, pitch, (mesh_atlas**)made);
                }));
        });

    public void Dispose() => _shape.Dispose();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class MeshCalls {
    internal delegate Fin<T> Walk<T>(nint held, uint* cancelled, double* share);
    internal delegate mesh_status Making(nint* made);
    internal delegate mesh_status Listing<T>(T* rows, nuint capacity, nuint* count) where T : unmanaged;

    public static IO<Unit> Loaded
        => IO.lift(static () => Checked(NativeMethods.mesh_interface_verify(NativeMethods.InterfaceDigest), typeof(NativeMethods)))
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MeshReason.Missing, typeof(NativeMethods), inner: error) : error);

    extension(NativeResource native) {
        public IO<T> Walked<T>(Option<IProgress<double>> progress, Walk<T> walk)
            => cancelToken.Bind(token => IO.lift(() => native.Retained(held =>
                NativeCall.Watched(progress.ValueUnsafe(), (cancelled, share) => walk(held, cancelled, share), token))));
    }

    public static T[] Rows<T>(int count, bool wanted = true) where T : unmanaged => wanted ? GC.AllocateUninitializedArray<T>(count, pinned: true) : [];

    public static T[] Rows<T>(Seq<T> values) where T : unmanaged {
        ReadOnlySpan<T> stated = values.AsSpan();
        T[] rows = Rows<T>(stated.Length);
        stated.CopyTo(rows);
        return rows;
    }

    public static T* First<T>(T[] pinned) where T : unmanaged => pinned.Length is 0 ? null : (T*)Marshal.UnsafeAddrOfPinnedArrayElement(pinned, 0);

    public static Fin<Unit> Checked(mesh_status status, object subject, Option<int> index = default)
        => status switch {
            mesh_status.done => unit,
            mesh_status.cancelled => Errors.Cancelled,
            mesh_status.invalid => Fault.Of(MeshReason.Invalid, subject, index),
            mesh_status.missing => Fault.Of(MeshReason.Missing, subject),
            mesh_status.out_of_memory => Fault.Of(MeshReason.OutOfMemory, subject),
            mesh_status.unsupported => Fault.Of(MeshReason.Unsupported, subject),
            mesh_status.failed => Fault.Of(MeshReason.Failed, subject),
        };

    public static Fin<T> Made<T>(object subject, Func<nint, T> held, Making call) {
        nint made = 0;
        nint* at = &made;
        return Checked(call(at), subject).Map(_ => held(*at));
    }

    public static Fin<ReadOnlyMemory<T>> Listed<T>(object subject, Listing<T> call, int capacity = 64) where T : unmanaged {
        T[] rows = Rows<T>(capacity);
        nuint available = (nuint)rows.Length;
        nuint* count = stackalloc nuint[1];
        return Checked(call(First(rows), available, count), subject).Bind(_ => *count switch {
            var found when found <= available => Fin.Succ<ReadOnlyMemory<T>>(rows.AsMemory(0, (int)found)),
            var found when found <= (nuint)System.Array.MaxLength => Listed(subject, call, (int)found),
            _ => Fault.Of(MeshReason.OutOfMemory, subject),
        });
    }
}
