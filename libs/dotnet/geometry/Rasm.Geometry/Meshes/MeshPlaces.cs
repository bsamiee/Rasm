using System.Buffers;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using static Rasm.Geometry.Meshes.MeshCalls;

namespace Rasm.Geometry.Meshes;

using UnitsNet;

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

public unsafe closed record MeshPlaces {
    public sealed record Sites(MeshScene Scene, ReadOnlyMemory<mesh_site> Held) : MeshPlaces;

    public sealed record Texels(MeshAtlas Atlas) : MeshPlaces {
        public Option<(MeshScene Scene, int Body)> Among { get; init; }

        public Option<Rectangle> Window { get; init; }

        public Length Detail { get; init; }
    }

    private delegate mesh_status Measure<TRows>(mesh_places* places, uint* cancelled, double* share, TRows rows);

    private IO<TRows> Read<TRows>(object subject, Func<int, TRows> rows, Measure<TRows> call, Option<IProgress<double>> progress) {
        return this switch {
            Sites { Scene: var scene, Held: var sites } => scene.Native.Walked(progress, (held, cancelled, share) => {
                using MemoryHandle pinned = sites.Pin();
                return Filled(new mesh_places { scene = (mesh_scene*)held, sites = (mesh_site*)pinned.Pointer, count = (nuint)sites.Length }, sites.Length, cancelled, share);
            }),
            Texels { Atlas: var atlas, Among: var among, Window: var window, Detail: var detail } => atlas.Native.Walked(progress, (held, cancelled, share) => {
                mesh_places laid = new() { atlas = (mesh_atlas*)held, window = window.IfNone(atlas.Whole), detail = (float)detail.Meters };
                return among.Match(
                    Some: row => row.Scene.Native.Retained(scene => Filled(laid with { scene = (mesh_scene*)scene, body = (uint)row.Body }, laid.window.Count, cancelled, share)),
                    None: () => Filled(laid, laid.window.Count, cancelled, share));
            }),
        };

        Fin<TRows> Filled(mesh_places places, int count, uint* cancelled, double* share) {
            TRows filled = rows(count);
            return Checked(call(&places, cancelled, share, filled), subject).Map(_ => filled);
        }
    }

    private static ReadOnlyMemory<T> Part<T>(T[] rows, int index, int parts) => rows.AsMemory(index * (rows.Length / parts), rows.Length / parts);

    // --- [SURFACE]

    public IO<MeshSurface> Surface(MeshRows wanted, MeshSpace space = MeshSpace.Scene, Option<Vector3> up = default, Option<IProgress<double>> progress = default) {
        return Read((wanted, space), count => (
                Sites: Wanted<mesh_site>(MeshRows.Sites, count), Charts: Wanted<uint>(MeshRows.Charts, count), Positions: Wanted<Vector4>(MeshRows.Positions, count), Normals: Wanted<Vector4>(MeshRows.Normals, count),
                Tangents: Wanted<Vector4>(MeshRows.Tangents, count), Facings: Wanted<Vector4>(MeshRows.Facings, count), Parts: Wanted<uint>(MeshRows.Parts, count)),
            (at, cancelled, share, rows) => NativeMethods.mesh_sites_read(at, space, up.IfNone(Vector3.UnitZ), cancelled, share, First(rows.Sites), First(rows.Charts), First(rows.Positions),
                First(rows.Normals), First(rows.Tangents), First(rows.Facings), First(rows.Parts)), progress)
            .Map(static rows => new MeshSurface(rows.Sites, rows.Charts, rows.Positions, rows.Normals, rows.Tangents, rows.Facings, rows.Parts));

        T[] Wanted<T>(MeshRows row, int count) where T : unmanaged => Rows<T>(wanted.HasFlag(row) ? count : 0);
    }

    // --- [SHAPE]

    public IO<Seq<(ReadOnlyMemory<Vector2> Bends, ReadOnlyMemory<Vector3> Directions)>> Curvature(
        Seq<Length> radii, float error = 0.02f, Option<MeshSpace> directions = default, Option<IProgress<double>> progress = default)
        => Read(radii, count => (Radii: Rows(radii.Map(static radius => (float)radius.Meters)), Bends: Rows<Vector2>(checked(count * radii.Count)),
                Directions: Rows<Vector3>(directions.IsSome ? checked(count * radii.Count) : 0)),
            (at, cancelled, share, rows) => NativeMethods.mesh_curvature_measure(
                at, First(rows.Radii), (nuint)rows.Radii.Length, error, directions.IfNone(MeshSpace.Raster), cancelled, share, First(rows.Bends), First(rows.Directions)), progress)
            .Map(rows => radii.Map((_, index) => (Part(rows.Bends, index, radii.Count), Part(rows.Directions, index, radii.Count))).Strict());

    public IO<(ReadOnlyMemory<float> Depths, ReadOnlyMemory<mesh_site> Ends)> Thickness(MeshThickness thickness, bool ends = false, Option<IProgress<double>> progress = default)
        => Read(thickness, count => (Depths: Rows<float>(count), Ends: Rows<mesh_site>(ends ? count : 0)), (at, cancelled, share, rows) => {
            mesh_thickness stated = thickness.Parameters();
            return NativeMethods.mesh_thickness_measure(at, &stated, cancelled, share, First(rows.Depths), First(rows.Ends));
        }, progress).Map(static rows => ((ReadOnlyMemory<float>)rows.Depths, (ReadOnlyMemory<mesh_site>)rows.Ends));

    // --- [SURROUNDINGS]

    public IO<(ReadOnlyMemory<Vector4> Open, ReadOnlyMemory<float> Received)> Openness(MeshOpenness openness, Option<IProgress<double>> progress = default)
        => Read(openness, static count => (Open: Rows<Vector4>(count), Received: Rows<float>(count)), (at, cancelled, share, rows) => {
            mesh_openness stated = openness.Parameters();
            return NativeMethods.mesh_openness_measure(at, &stated, cancelled, share, First(rows.Open), First(rows.Received));
        }, progress).Map(static rows => ((ReadOnlyMemory<Vector4>)rows.Open, (ReadOnlyMemory<float>)rows.Received));

    public IO<MeshLineReadings> Nearest(MeshLines lines, Length reach, Vector3 up, Option<IProgress<double>> progress = default)
        => Read(reach, static count => (Distances: Rows<float>(count), Heights: Rows<float>(count), Strokes: Rows<Vector4>(count), Lines: Rows<uint>(count)),
            (at, cancelled, share, rows) => lines.Native.Retained(drawn => NativeMethods.mesh_lines_measure(
                (mesh_lines*)drawn, at, (float)reach.Meters, up, cancelled, share, First(rows.Distances), First(rows.Heights), First(rows.Strokes), First(rows.Lines))), progress)
            .Map(static rows => new MeshLineReadings(rows.Distances, rows.Heights, rows.Strokes, rows.Lines));

    public IO<MeshWater> Water(MeshDrainage drainage, float error = 0.005f, Option<IProgress<double>> progress = default)
        => Read(nameof(Water), static count => (Runoff: Rows<Vector2>(count), Arriving: Rows<float>(count), Unsheltered: Rows<float>(count), Splash: Rows<float>(count)),
            (at, cancelled, share, rows) => drainage.Native.Retained(held => NativeMethods.mesh_drainage_measure(
                (mesh_drainage*)held, at, error, cancelled, share, First(rows.Runoff), First(rows.Arriving), First(rows.Unsheltered), First(rows.Splash))), progress)
            .Map(static rows => new MeshWater(rows.Runoff, rows.Arriving, rows.Unsheltered, rows.Splash));
}

// --- [PARAMETERS] ----------------------------------------------------------------------

public static class MeshParameters {
    extension(NonCryptographicHashAlgorithm hash) {
        public void Append(MeshOpenness openness) => hash.Append(MemoryMarshal.AsBytes<mesh_openness>([openness.Parameters()]));

        public void Append(MeshThickness thickness) => hash.Append(MemoryMarshal.AsBytes<mesh_thickness>([thickness.Parameters()]));

        public void Append(MeshRain rain) => hash.Append(MemoryMarshal.AsBytes<mesh_rain>([rain.Parameters()]));
    }
}
