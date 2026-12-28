using System.Buffers;
using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using static Rasm.Geometry.Meshes.MeshCalls;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Where to measure. Every measure takes either kind, and one that was cancelled gives nothing")]
public closed record MeshPlaces {
    [Description("Places on the bodies of a scene, one by one")]
    public sealed record Sites(MeshScene Scene, ReadOnlyMemory<mesh_site> Held) : MeshPlaces;

    [Description("Texels of an atlas from the top row. They are measured only where values change, joined between, and never across a crease or a seam. A texel has the same value in every window")]
    public sealed record Texels(MeshAtlas Atlas) : MeshPlaces {
        [Description("The bodies around the shape, and which of them it is. Omit for the shape by itself, which is enough for curvature and thickness")]
        public Option<(MeshScene Scene, int Body)> Among { get; init; }

        [Description("Omit for the whole")]
        public Option<mesh_window> Window { get; init; }

        [Description("Width in meters of the smallest thing whose effect counts, 0 to go by the values alone")]
        public float Detail { get; init; }
    }
}

[Description("Nearest line to each place, with the largest number for both where none is within reach. Heights are meters above it against gravity. Strokes hold the meters from the start of the line, the side, "
    + "the width and the pressure")]
public sealed record MeshLinePlanes(ReadOnlyMemory<float> Distances, ReadOnlyMemory<float> Heights, ReadOnlyMemory<Vector4> Strokes, ReadOnlyMemory<uint> Lines);

[Description("Water for rain of unit depth on open ground. Runoff is the volume that crosses a meter of width to the right and down the texture, arriving the depth that lands, unsheltered the depth the same face "
    + "takes with nothing around it, and splash the depth thrown there by drops landing nearby")]
public sealed record MeshWater(ReadOnlyMemory<Vector2> Runoff, ReadOnlyMemory<float> Arriving, ReadOnlyMemory<float> Unsheltered, ReadOnlyMemory<float> Splash) {
    [Description("Share of the rain a face takes in the open that arrives, and 1 for a face that takes none there")]
    public ReadOnlyMemory<float> Share
        => MemoryMarshal.ToEnumerable(Arriving).Zip(MemoryMarshal.ToEnumerable(Unsheltered), static (arriving, free) => free > 0f ? arriving / free : 1f).ToArray();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class MeshMeasures {
    private delegate mesh_status PlacesCall<TRows>(mesh_places* places, uint* cancelled, double* share, TRows rows);

    extension(MeshPlaces places) {
        private IO<TRows> Read<TRows>(object subject, Func<int, TRows> rows, PlacesCall<TRows> call, Option<IProgress<double>> progress)
            => from token in cancelToken
               from read in IO.lift(() => {
                   return places switch {
                       MeshPlaces.Sites { Scene: var scene, Held: var sites } => scene.Native.Retained(held => {
                           using MemoryHandle pinned = sites.Pin();
                           return Filled(new mesh_places { scene = (mesh_scene*)held, sites = (mesh_site*)pinned.Pointer, count = (nuint)sites.Length }, sites.Length);
                       }),
                       MeshPlaces.Texels texels => texels.Atlas.Native.Retained(atlas => {
                           mesh_window window = texels.Window.IfNone(texels.Atlas.Whole);
                           mesh_places laid = new() { atlas = (mesh_atlas*)atlas, window = window, detail = texels.Detail };
                           int count = checked((int)(window.width * window.height));
                           return texels.Among.Match(
                               Some: among => among.Scene.Native.Retained(scene => Filled(laid with { scene = (mesh_scene*)scene, body = (uint)among.Body }, count)),
                               None: () => Filled(laid, count));
                       }),
                   };

                   Fin<TRows> Filled(mesh_places stated, int count) => NativeCall.Watched(token, progress.ValueUnsafe(), (cancelled, share) => {
                       mesh_places at = stated;
                       TRows filled = rows(count);
                       return Checked(call(&at, cancelled, share, filled), subject).Map(_ => filled);
                   });
               })
               select read;

        // --- [SITES]

        [Description("Points in meters with coverage in the fourth lane")]
        public IO<ReadOnlyMemory<Vector4>> Positions(mesh_space space = mesh_space.scene, Option<IProgress<double>> progress = default)
            => places.Read(space, Rows<Vector4>, (at, cancelled, share, rows) => NativeMethods.mesh_sites_read(at, space, default, cancelled, share, First(rows), null, null, null, null), progress)
                .Map(static rows => (ReadOnlyMemory<Vector4>)rows);

        [Description("Normals with coverage in the fourth lane, and tangents along rising u with the sign of the bitangent there")]
        public IO<(ReadOnlyMemory<Vector4> Normals, ReadOnlyMemory<Vector4> Tangents)> Axes(mesh_space space = mesh_space.scene, Option<IProgress<double>> progress = default)
            => places.Read(space, static count => (Normals: Rows<Vector4>(count), Tangents: Rows<Vector4>(count)), (at, cancelled, share, rows) =>
                    NativeMethods.mesh_sites_read(at, space, default, cancelled, share, null, First(rows.Normals), First(rows.Tangents), null, null), progress)
                .Map(static rows => ((ReadOnlyMemory<Vector4>)rows.Normals, (ReadOnlyMemory<Vector4>)rows.Tangents));

        [Description("Gravity to the right and down the texture, the outward normal against up, and coverage")]
        public IO<ReadOnlyMemory<Vector4>> Facing(Vector3 up, Option<IProgress<double>> progress = default)
            => places.Read(up, Rows<Vector4>, (at, cancelled, share, rows) => NativeMethods.mesh_sites_read(at, mesh_space.raster, up, cancelled, share, null, null, null, First(rows), null), progress)
                .Map(static rows => (ReadOnlyMemory<Vector4>)rows);

        [Description("Name of the part under each place, which stays the same while other parts change")]
        public IO<ReadOnlyMemory<uint>> Parts(Option<IProgress<double>> progress = default)
            => places.Read(nameof(Parts), Rows<uint>, static (at, cancelled, share, rows) => NativeMethods.mesh_sites_read(at, mesh_space.scene, default, cancelled, share, null, null, null, null, First(rows)), progress)
                .Map(static rows => (ReadOnlyMemory<uint>)rows);

        // --- [SHAPE]

        [Description("Largest and smallest curvature within each radius, positive on crests. The error is a share of the curvature of a ball of that radius. With axes for them it also gives the way the largest "
            + "runs, and measures every texel for that")]
        public IO<Seq<(ReadOnlyMemory<Vector2> Bends, ReadOnlyMemory<Vector3> Directions)>> Curvature(
            Seq<float> radii, float error = 0.02f, Option<mesh_space> directions = default, Option<IProgress<double>> progress = default)
            => from stated in IO.lift(() => {
                float[] pinned = Rows<float>(radii.Count);
                radii.AsSpan().CopyTo(pinned);
                return pinned;
            })
               from rows in places.Read(radii, count => (Bends: Rows<Vector2>(checked(count * stated.Length)), Directions: Rows<Vector3>(directions.IsSome ? checked(count * stated.Length) : 0)),
                   (at, cancelled, share, rows) => NativeMethods.mesh_curvature_measure(at, First(stated), (nuint)stated.Length, error, directions.IfNone(mesh_space.raster), cancelled, share,
                       First(rows.Bends), directions.IsSome ? First(rows.Directions) : null), progress)
               let count = rows.Bends.Length / int.Max(1, stated.Length)
               select toSeq(Range(0, stated.Length)).Map(index => ((ReadOnlyMemory<Vector2>)rows.Bends.AsMemory(index * count, count),
                   directions.IsSome ? (ReadOnlyMemory<Vector3>)rows.Directions.AsMemory(index * count, count) : default)).Strict();

        [Description("Meters of its own body behind each place, 0 for one with no far side. Asked for the site each shortest way out ends at, it measures every texel")]
        public IO<(ReadOnlyMemory<float> Depths, ReadOnlyMemory<mesh_site> Ends)> Thickness(mesh_thickness thickness, bool ends = false, Option<IProgress<double>> progress = default)
            => places.Read(thickness, count => (Depths: Rows<float>(count), Ends: Rows<mesh_site>(ends ? count : 0)), (at, cancelled, share, rows) => {
                mesh_thickness stated = thickness;
                return NativeMethods.mesh_thickness_measure(at, &stated, cancelled, share, First(rows.Depths), ends ? First(rows.Ends) : null);
            }, progress).Map(static rows => ((ReadOnlyMemory<float>)rows.Depths, (ReadOnlyMemory<mesh_site>)rows.Ends));

        // --- [SURROUNDINGS]

        [Description("Mean open direction with the open share, and what arrives against a surface in the open that faces the middle of the search")]
        public IO<(ReadOnlyMemory<Vector4> Open, ReadOnlyMemory<float> Received)> Openness(mesh_openness openness, Option<IProgress<double>> progress = default)
            => places.Read(openness, static count => (Open: Rows<Vector4>(count), Received: Rows<float>(count)), (at, cancelled, share, rows) => {
                mesh_openness stated = openness;
                return NativeMethods.mesh_openness_measure(at, &stated, cancelled, share, First(rows.Open), First(rows.Received));
            }, progress).Map(static rows => ((ReadOnlyMemory<Vector4>)rows.Open, (ReadOnlyMemory<float>)rows.Received));

        public IO<MeshLinePlanes> Nearest(MeshLines lines, float reach, Vector3 up, Option<IProgress<double>> progress = default)
            => places.Read(reach, static count => (Distances: Rows<float>(count), Heights: Rows<float>(count), Strokes: Rows<Vector4>(count), Lines: Rows<uint>(count)),
                (at, cancelled, share, rows) => lines.Native.Retained(drawn => NativeMethods.mesh_lines_measure(
                    (mesh_lines*)drawn, at, reach, up, cancelled, share, First(rows.Distances), First(rows.Heights), First(rows.Strokes), First(rows.Lines))), progress)
                .Map(static rows => new MeshLinePlanes(rows.Distances, rows.Heights, rows.Strokes, rows.Lines));

        [Description("The error is the greatest one of the splash, as a depth")]
        public IO<MeshWater> Water(MeshDrainage drainage, float error = 0.005f, Option<IProgress<double>> progress = default)
            => places.Read(nameof(Water), static count => (Runoff: Rows<Vector2>(count), Arriving: Rows<float>(count), Unsheltered: Rows<float>(count), Splash: Rows<float>(count)),
                (at, cancelled, share, rows) => drainage.Native.Retained(held => NativeMethods.mesh_drainage_measure(
                    (mesh_drainage*)held, at, error, cancelled, share, First(rows.Runoff), First(rows.Arriving), First(rows.Unsheltered), First(rows.Splash))), progress)
                .Map(static rows => new MeshWater(rows.Runoff, rows.Arriving, rows.Unsheltered, rows.Splash));
    }
}
