using System.Buffers;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using UnitsNet;
using static Rasm.Geometry.Meshes.MeshCalls;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum MeshRows {
    None = 0,
    Sites = 1 << 0,
    Charts = 1 << 1,
    Positions = 1 << 2,
    Normals = 1 << 3,
    Tangents = 1 << 4,
    Facings = 1 << 5,
    Parts = 1 << 6,
    Distances = 1 << 7,
    Heights = 1 << 8,
    Strokes = 1 << 9,
    Lines = 1 << 10,
    Open = 1 << 11,
    Received = 1 << 12,
    Runoff = 1 << 13,
    Arriving = 1 << 14,
    Unsheltered = 1 << 15,
    Splash = 1 << 16,
    Depths = 1 << 17,
    Ends = 1 << 18,
}

public sealed record MeshSurface(
    ReadOnlyMemory<mesh_site> Sites, ReadOnlyMemory<uint> Charts, ReadOnlyMemory<Vector4> Positions, ReadOnlyMemory<Vector4> Normals, ReadOnlyMemory<Vector4> Tangents, ReadOnlyMemory<Vector4> Facings,
    ReadOnlyMemory<uint> Parts);

public sealed record MeshLineReadings(ReadOnlyMemory<float> Distances, ReadOnlyMemory<float> Heights, ReadOnlyMemory<Vector4> Strokes, ReadOnlyMemory<uint> Lines);

public sealed record MeshWater(ReadOnlyMemory<Vector2> Runoff, ReadOnlyMemory<float> Arriving, ReadOnlyMemory<float> Unsheltered, ReadOnlyMemory<float> Splash) {
    public ReadOnlyMemory<float> Share
        => MemoryMarshal.ToEnumerable(Arriving).Zip(MemoryMarshal.ToEnumerable(Unsheltered), static (arriving, free) => free > 0f ? arriving / free : 1f).ToArray();

    public ReadOnlyMemory<Vector2> Flow(Speed rainfall) {
        float intensity = (float)rainfall.MillimetersPerHour;
        return MemoryMarshal.ToEnumerable(Runoff).Select(ground => intensity * ground).ToArray();
    }
}

public closed unsafe record MeshPlaces {
    public sealed record Sites(MeshScene Scene, ReadOnlyMemory<mesh_site> Held) : MeshPlaces;

    public sealed record Texels(MeshAtlas Atlas) : MeshPlaces {
        public Option<(MeshScene Scene, uint Body)> Among { get; init; }
        public Option<Rectangle> Window { get; init; }
        public UnitsNet.Length Detail { get; init; }
    }

    private delegate mesh_status Measure<TRows>(mesh_places* places, uint* cancelled, double* share, TRows rows);

    private IO<TRows> Read<TRows>(object subject, Func<int, TRows> rows, Measure<TRows> call, Option<IProgress<double>> progress, int layers = 1) {
        return this switch {
            Sites { Scene: var scene, Held: var sites } => scene.Native.Walked(progress, (held, cancelled, share) => {
                using MemoryHandle pinned = sites.Pin();
                return Filled(new mesh_places { scene = (mesh_scene*)held, sites = (mesh_site*)pinned.Pointer, count = (nuint)sites.Length }, sites.Length, cancelled, share);
            }),
            Texels { Atlas: var atlas, Among: var among, Window: var window, Detail: var detail } => atlas.Native.Walked(progress, (held, cancelled, share) => {
                mesh_places laid = new() { atlas = (mesh_atlas*)held, window = window.IfNone(atlas.Whole), detail = (float)detail.Meters };
                return atlas.Count(laid.window).Bind(count => among.Match(
                    Some: row => row.Scene.Native.Retained(scene => Filled(laid with { scene = (mesh_scene*)scene, body = row.Body }, count, cancelled, share)),
                    None: () => Filled(laid, count, cancelled, share)));
            }),
        };

        Fin<TRows> Filled(mesh_places places, int count, uint* cancelled, double* share) {
            mesh_places* at = &places;
            return from fits in Fault.Unless(count <= System.Array.MaxLength / int.Max(1, layers), MeshReason.OutOfMemory, subject)
                   let filled = rows(count * layers)
                   from measured in Checked(call(at, cancelled, share, filled), subject)
                   select filled;
        }
    }

    // --- [SURFACE]

    public IO<MeshSurface> Surface(MeshRows wanted, MeshSpace space = MeshSpace.Scene, Option<Vector3> up = default, Option<IProgress<double>> progress = default) {
        return Read((wanted, space), count => (
                Sites: Wanted<mesh_site>(MeshRows.Sites, count), Charts: Wanted<uint>(MeshRows.Charts, count), Positions: Wanted<Vector4>(MeshRows.Positions, count), Normals: Wanted<Vector4>(MeshRows.Normals, count),
                Tangents: Wanted<Vector4>(MeshRows.Tangents, count), Facings: Wanted<Vector4>(MeshRows.Facings, count), Parts: Wanted<uint>(MeshRows.Parts, count)),
            (at, cancelled, share, rows) => NativeMethods.mesh_sites_read(at, space, up.IfNone(Vector3.Zero), cancelled, share, First(rows.Sites), First(rows.Charts), First(rows.Positions),
                First(rows.Normals), First(rows.Tangents), First(rows.Facings), First(rows.Parts)), progress)
            .Map(static rows => new MeshSurface(rows.Sites, rows.Charts, rows.Positions, rows.Normals, rows.Tangents, rows.Facings, rows.Parts));

        T[] Wanted<T>(MeshRows row, int count) where T : unmanaged => Rows<T>(count, wanted.HasFlag(row));
    }

    // --- [SHAPE]

    public IO<Seq<(ReadOnlyMemory<Vector2> Bends, ReadOnlyMemory<Vector3> Directions)>> Curvature(
        Seq<UnitsNet.Length> radii, float error = 0.02f, Option<MeshSpace> directions = default, bool bends = true, Option<IProgress<double>> progress = default)
        => Read(radii, count => (Radii: Rows(radii.Map(static radius => (float)radius.Meters)), Bends: Rows<Vector2>(count, bends),
                Directions: Rows<Vector3>(count, directions.IsSome)),
            (at, cancelled, share, rows) => NativeMethods.mesh_curvature_measure(
                at, First(rows.Radii), (nuint)rows.Radii.Length, error, directions.IfNone(MeshSpace.Raster), cancelled, share, First(rows.Bends), First(rows.Directions)), progress, radii.Count)
            .Map(rows => radii.Map((_, index) => (Part(rows.Bends, index, radii.Count), Part(rows.Directions, index, radii.Count))).Strict());

    private static ReadOnlyMemory<T> Part<T>(T[] rows, int index, int parts) => rows.AsMemory(index * (rows.Length / parts), rows.Length / parts);

    public IO<(ReadOnlyMemory<float> Depths, ReadOnlyMemory<mesh_site> Ends)> Thickness(
        MeshThickness thickness, MeshRows wanted = MeshRows.Depths, Option<IProgress<double>> progress = default)
        => Read(thickness, count => (Depths: Rows<float>(count, wanted.HasFlag(MeshRows.Depths)), Ends: Rows<mesh_site>(count, wanted.HasFlag(MeshRows.Ends))), (at, cancelled, share, rows) => {
            mesh_thickness stated = thickness.Parameters();
            return NativeMethods.mesh_thickness_measure(at, &stated, cancelled, share, First(rows.Depths), First(rows.Ends));
        }, progress).Map(static rows => ((ReadOnlyMemory<float>)rows.Depths, (ReadOnlyMemory<mesh_site>)rows.Ends));

    // --- [SURROUNDINGS]

    public IO<(ReadOnlyMemory<Vector4> Open, ReadOnlyMemory<float> Received)> Openness(
        MeshOpenness openness, MeshRows wanted = MeshRows.Open | MeshRows.Received, Option<IProgress<double>> progress = default)
        => Read(openness, count => (Open: Rows<Vector4>(count, wanted.HasFlag(MeshRows.Open)), Received: Rows<float>(count, wanted.HasFlag(MeshRows.Received))), (at, cancelled, share, rows) => {
            mesh_openness stated = openness.Parameters();
            return NativeMethods.mesh_openness_measure(at, &stated, cancelled, share, First(rows.Open), First(rows.Received));
        }, progress).Map(static rows => ((ReadOnlyMemory<Vector4>)rows.Open, (ReadOnlyMemory<float>)rows.Received));

    public IO<MeshLineReadings> Nearest(MeshLines lines, UnitsNet.Length reach, MeshRows wanted, Option<Vector3> up = default, Option<IProgress<double>> progress = default)
        => Read(reach, count => (Distances: Rows<float>(count, wanted.HasFlag(MeshRows.Distances)), Heights: Rows<float>(count, wanted.HasFlag(MeshRows.Heights)),
                Strokes: Rows<Vector4>(count, wanted.HasFlag(MeshRows.Strokes)), Lines: Rows<uint>(count, wanted.HasFlag(MeshRows.Lines))),
            (at, cancelled, share, rows) => lines.Native.Retained(drawn => NativeMethods.mesh_lines_measure(
                (mesh_lines*)drawn, at, (float)reach.Meters, up.IfNone(Vector3.Zero), cancelled, share, First(rows.Distances), First(rows.Heights), First(rows.Strokes), First(rows.Lines))), progress)
            .Map(static rows => new MeshLineReadings(rows.Distances, rows.Heights, rows.Strokes, rows.Lines));

    public IO<MeshWater> Water(MeshDrainage drainage, MeshRows wanted = MeshRows.Runoff | MeshRows.Arriving | MeshRows.Unsheltered | MeshRows.Splash,
        float error = 0.005f, Option<IProgress<double>> progress = default)
        => Read(nameof(Water), count => (Runoff: Rows<Vector2>(count, wanted.HasFlag(MeshRows.Runoff)), Arriving: Rows<float>(count, wanted.HasFlag(MeshRows.Arriving)),
                Unsheltered: Rows<float>(count, wanted.HasFlag(MeshRows.Unsheltered)), Splash: Rows<float>(count, wanted.HasFlag(MeshRows.Splash))),
            (at, cancelled, share, rows) => drainage.Native.Retained(held => NativeMethods.mesh_drainage_measure(
                (mesh_drainage*)held, at, error, cancelled, share, First(rows.Runoff), First(rows.Arriving), First(rows.Unsheltered), First(rows.Splash))), progress)
            .Map(static rows => new MeshWater(rows.Runoff, rows.Arriving, rows.Unsheltered, rows.Splash));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MeshParameters {
    extension(NonCryptographicHashAlgorithm hash) {
        public void Append(MeshOpenness openness) => hash.Append(MemoryMarshal.AsBytes([openness.Parameters()]));
        public void Append(MeshThickness thickness) => hash.Append(MemoryMarshal.AsBytes([thickness.Parameters()]));
        public void Append(MeshRain rain) => hash.Append(MemoryMarshal.AsBytes([rain.Parameters()]));
    }
}
