using System.Buffers;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeshStroke(ReadOnlyMemory<mesh_line_point> Points) {
    public bool Closed { get; init; }
}

public sealed unsafe class MeshLines : MeshHandle {
    internal MeshLines(nint lines) : base(lines) { }

    private protected override void Destroy(nint value) => NativeMethods.mesh_lines_destroy((mesh_lines*)value);

    public static IO<MeshLines> Of(params Seq<MeshStroke> strokes)
        => (from pinned in use(() => strokes.Map(static stroke => (Stroke: stroke, Pin: stroke.Points.Pin())).Strict(),
                static rows => IO.lift(() => rows.Iter(static row => row.Pin.Dispose())))
            from made in IO.lift(() => {
                mesh_line[] stated = Rows<mesh_line>(pinned.Count);
                pinned.Map(static row => new mesh_line {
                    points = (mesh_line_point*)row.Pin.Pointer, count = (nuint)row.Stroke.Points.Length, closed = row.Stroke.Closed ? 1u : 0u,
                }).AsSpan().CopyTo(stated);
                mesh_lines* made = null;
                mesh_lines** lines = &made;
                Fin<Unit> created = Checked(NativeMethods.mesh_lines_create(First(stated), (nuint)stated.Length, lines), nameof(MeshStroke));
                GC.KeepAlive(stated);
                return created.Map(_ => new MeshLines((nint)(*lines)));
            }).MapFail(Absent)
            select made).Bracket();

    public ReadOnlyMemory<mesh_segment> Segments
        => Retained(static lines => {
            mesh_segment* first = null;
            nuint count = NativeMethods.mesh_lines_segments_read((mesh_lines*)lines, &first);
            return (ReadOnlyMemory<mesh_segment>)new ReadOnlySpan<mesh_segment>(first, checked((int)count)).ToArray();
        });
}
