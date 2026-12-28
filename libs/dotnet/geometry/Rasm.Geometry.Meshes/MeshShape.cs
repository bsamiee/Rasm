namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class MeshShape : MeshHandle {
    public (double X, double Y, double Z) Origin { get; }

    private MeshShape(nint shape, (double X, double Y, double Z) origin) : base(shape) => Origin = origin;

    private protected override void Destroy(nint value) => NativeMethods.mesh_shape_destroy((mesh_shape*)value);

    public static IO<Seq<MeshShape>> Prepared(params Seq<MeshBody> bodies)
        => (from token in cancelToken
            from pinned in bodies.Map(static (body, index) => (Body: body, Index: index)).TraverseM(static row => use(IO.lift(row.Body.Pin()
                .MapFail(error => Fault.Contextualize(error, MeshReason.Invalid, nameof(MeshBody), row.Index))))).As()
            from shapes in IO.lift(() => {
                mesh_body[] stated = Rows<mesh_body>(pinned.Count);
                pinned.Map(static mesh => mesh.Body).AsSpan().CopyTo(stated);
                nint[] made = Rows<nint>(stated.Length);
                nuint refused = 0;
                nuint* at = &refused;
                return Cancelable(token, cancellation => Checked(
                        NativeMethods.mesh_shapes_create(First(stated), (nuint)stated.Length, cancellation, at, (mesh_shape**)First(made)), nameof(MeshBody), (int)*at))
                    .Map(_ => bodies.Map((body, index) => new MeshShape(made[index], body.Origin)).Strict());
            }).MapFail(Absent)
            select shapes).Bracket();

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

public sealed unsafe class MeshAtlas : MeshHandle {
    public mesh_raster Raster { get; }

    public float Pitch { get; }

    internal MeshAtlas(nint atlas, mesh_raster raster, float pitch) : base(atlas) => (Raster, Pitch) = (raster, pitch);

    private protected override void Destroy(nint value) => NativeMethods.mesh_atlas_destroy((mesh_atlas*)value);

    internal int Texels => checked((int)(Raster.width * Raster.height));

    public IO<(ReadOnlyMemory<mesh_site> Sites, ReadOnlyMemory<uint> Charts)> Sites(int body, Option<mesh_window> window = default)
        => IO.lift(() => Retained(atlas => {
            mesh_window read = Within(window);
            (mesh_site[] sites, uint[] charts) = (Rows<mesh_site>(Count(read)), Rows<uint>(Count(read)));
            return Checked(NativeMethods.mesh_atlas_sites_read((mesh_atlas*)atlas, &read, (uint)body, First(sites), First(charts)), read)
                .Map(_ => ((ReadOnlyMemory<mesh_site>)sites, (ReadOnlyMemory<uint>)charts));
        }));

    public IO<ReadOnlyMemory<mesh_continuation>> Continuations(int reach, Option<mesh_window> window = default)
        => IO.lift(() => Retained(atlas => {
            mesh_window read = Within(window);
            mesh_continuation[] rows = Rows<mesh_continuation>(Count(read));
            return Checked(NativeMethods.mesh_atlas_continue((mesh_atlas*)atlas, &read, (uint)reach, First(rows)), read).Map(_ => (ReadOnlyMemory<mesh_continuation>)rows);
        }));

    private mesh_window Within(Option<mesh_window> window) => window.IfNone(() => new() { width = Raster.width, height = Raster.height });

    private static int Count(mesh_window window) => checked((int)(window.width * window.height));
}
