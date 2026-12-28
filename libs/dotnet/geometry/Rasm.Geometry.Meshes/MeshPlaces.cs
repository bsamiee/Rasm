using System.Buffers;
using System.ComponentModel;
using System.Drawing;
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
    [Description("Pieces of an atlas numbered from 1, 0 where none lies. The top bit is set for one that lies mirrored over the shape")]
    Charts = 1 << 1,
    [Description("Meters, with coverage in the fourth lane")]
    Positions = 1 << 2,
    [Description("Outward, with coverage in the fourth lane")]
    Normals = 1 << 3,
    [Description("Along rising u, with the sign of the bitangent in the fourth lane")]
    Tangents = 1 << 4,
    [Description("Gravity to the right and down the texture, the outward normal against up, and coverage")]
    Facings = 1 << 5,
    [Description("Name of the part under each place, which stays the same while other parts change")]
    Parts = 1 << 6,
}

[Description("The surface under each place, with the rows asked for and none in the others. A texel whose center lies past a border shows where the surface goes on, with the share a chart still covers of it, or -1 for none")]
public sealed record MeshSurface(
    ReadOnlyMemory<mesh_site> Sites, ReadOnlyMemory<uint> Charts, ReadOnlyMemory<Vector4> Positions, ReadOnlyMemory<Vector4> Normals, ReadOnlyMemory<Vector4> Tangents, ReadOnlyMemory<Vector4> Facings,
    ReadOnlyMemory<uint> Parts);

[Description("Nearest line to each place, with the largest number for both where none is within reach. Heights are meters above it against gravity. Strokes hold the meters from the start of the line, the side, "
    + "the width and the pressure")]
public sealed record MeshLineReadings(ReadOnlyMemory<float> Distances, ReadOnlyMemory<float> Heights, ReadOnlyMemory<Vector4> Strokes, ReadOnlyMemory<uint> Lines);

[Description("Water for rain of unit depth on open ground. Runoff is the volume that crosses a meter of width to the right and down the texture, arriving the depth that lands, unsheltered the depth the same face "
    + "takes with nothing around it, and splash the depth thrown there by drops landing nearby")]
public sealed record MeshWater(ReadOnlyMemory<Vector2> Runoff, ReadOnlyMemory<float> Arriving, ReadOnlyMemory<float> Unsheltered, ReadOnlyMemory<float> Splash) {
    [Description("Share of the rain a face takes in the open that arrives, and 1 for a face that takes none there")]
    public ReadOnlyMemory<float> Share
        => MemoryMarshal.ToEnumerable(Arriving).Zip(MemoryMarshal.ToEnumerable(Unsheltered), static (arriving, free) => free > 0f ? arriving / free : 1f).ToArray();

    [Description("Liters an hour that cross each meter of width, to the right and down the texture, in steady rain of this intensity on open ground")]
    public ReadOnlyMemory<Vector2> Flow(Speed rainfall) {
        float intensity = (float)rainfall.MillimetersPerHour;
        return MemoryMarshal.ToEnumerable(Runoff).Select(ground => intensity * ground).ToArray();
    }
}

[Description("Where to measure. Every measure takes either kind, and one that was cancelled gives nothing")]
public unsafe closed record MeshPlaces {
    [Description("Places on the bodies of a scene, one by one")]
    public sealed record Sites(MeshScene Scene, ReadOnlyMemory<mesh_site> Held) : MeshPlaces;

    [Description("Texels of an atlas from the top row. They are measured only where values change, joined between, and never across a crease or a seam. A texel has the same value in every window")]
    public sealed record Texels(MeshAtlas Atlas) : MeshPlaces {
        [Description("The bodies around the shape, and which of them it is. Omit for the shape by itself, which is enough for curvature and thickness")]
        public Option<(MeshScene Scene, int Body)> Among { get; init; }

        [Description("Omit for the whole")]
        public Option<Rectangle> Window { get; init; }

        [Description("Width of the smallest thing whose effect counts, 0 to go by the values alone")]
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

    [Description("Reads all rows asked for in one walk. The space is that of positions, normals and tangents, and up is z where omitted")]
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

    [Description("Largest and smallest curvature within each radius, positive on crests. The error is a share of the curvature of a ball of that radius. With axes for them it also gives the way the largest "
        + "runs, and measures every texel for that")]
    public IO<Seq<(ReadOnlyMemory<Vector2> Bends, ReadOnlyMemory<Vector3> Directions)>> Curvature(
        Seq<Length> radii, float error = 0.02f, Option<MeshSpace> directions = default, Option<IProgress<double>> progress = default)
        => Read(radii, count => (Radii: Rows(radii.Map(static radius => (float)radius.Meters)), Bends: Rows<Vector2>(checked(count * radii.Count)),
                Directions: Rows<Vector3>(directions.IsSome ? checked(count * radii.Count) : 0)),
            (at, cancelled, share, rows) => NativeMethods.mesh_curvature_measure(
                at, First(rows.Radii), (nuint)rows.Radii.Length, error, directions.IfNone(MeshSpace.Raster), cancelled, share, First(rows.Bends), First(rows.Directions)), progress)
            .Map(rows => radii.Map((_, index) => (Part(rows.Bends, index, radii.Count), Part(rows.Directions, index, radii.Count))).Strict());

    [Description("Meters of its own body behind each place, 0 for one with no far side. Asked for the site each shortest way out ends at, it measures every texel")]
    public IO<(ReadOnlyMemory<float> Depths, ReadOnlyMemory<mesh_site> Ends)> Thickness(MeshThickness thickness, bool ends = false, Option<IProgress<double>> progress = default)
        => Read(thickness, count => (Depths: Rows<float>(count), Ends: Rows<mesh_site>(ends ? count : 0)), (at, cancelled, share, rows) => {
            mesh_thickness stated = thickness.Parameters();
            return NativeMethods.mesh_thickness_measure(at, &stated, cancelled, share, First(rows.Depths), First(rows.Ends));
        }, progress).Map(static rows => ((ReadOnlyMemory<float>)rows.Depths, (ReadOnlyMemory<mesh_site>)rows.Ends));

    // --- [SURROUNDINGS]

    [Description("Mean open direction with the open share, and what arrives against a surface in the open that faces the middle of the search")]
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

    [Description("The error is the greatest one of the splash, as a depth")]
    public IO<MeshWater> Water(MeshDrainage drainage, float error = 0.005f, Option<IProgress<double>> progress = default)
        => Read(nameof(Water), static count => (Runoff: Rows<Vector2>(count), Arriving: Rows<float>(count), Unsheltered: Rows<float>(count), Splash: Rows<float>(count)),
            (at, cancelled, share, rows) => drainage.Native.Retained(held => NativeMethods.mesh_drainage_measure(
                (mesh_drainage*)held, at, error, cancelled, share, First(rows.Runoff), First(rows.Arriving), First(rows.Unsheltered), First(rows.Splash))), progress)
            .Map(static rows => new MeshWater(rows.Runoff, rows.Arriving, rows.Unsheltered, rows.Splash));
}
