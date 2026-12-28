using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Storage.Digests;

namespace Rasm.Materials.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SurfaceMeasures(params Seq<material_property> Properties) {
    public Vector3 Up { get; init; } = Vector3.UnitZ;
    public float Reach { get; init; } = 10f;
    public float Gap { get; init; } = 0.002f;
    public float Crease { get; init; } = float.Pi / 6f;
    public Option<Seq<float>> Radii { get; init; }
    public mesh_openness Sky { get; init; } = new() { spread = float.Pi / 2f, error = 0.02f };
    public mesh_thickness Depth { get; init; } = new() { spread = float.Pi / 6f, reach = 1f, error = 0.05f };
    public mesh_rain Rain { get; init; } = new() { gusts = 0.1f, spacing = 0.01f, cling = 0.35f, splash = 0.2f, rebound = 0.3f };

    [Description("Width in meters of the smallest thing whose effect counts. Places are measured no farther apart, and closer where a value changes")]
    public float Detail { get; init; }

    public UInt128 Digest => ContentKeys.Of(nameof(SurfaceMeasures), hash => hash
        .Bytes(MemoryMarshal.AsBytes<float>([Up.X, Up.Y, Up.Z, Reach, Gap, Crease, Detail]))
        .Bytes(MemoryMarshal.AsBytes<float>([.. Radii.IfNone([])]))
        .Bytes(MemoryMarshal.AsBytes<mesh_openness>([Sky]))
        .Bytes(MemoryMarshal.AsBytes<mesh_thickness>([Depth]))
        .Bytes(MemoryMarshal.AsBytes<mesh_rain>([Rain])));

    public static bool ReadsNeighbors(material_property property) => SurfaceMeasure.Items.Any(measure => measure.Among && measure.Properties.Exists(held => held == property));

    [Description("How far a measured value may be off, 0 for one that is exact")]
    public float Error(material_property property) => property switch {
        material_property.sky or material_property.visibility => Sky.error,
        material_property.contact or material_property.contact_height => Gap,
        material_property.rain or material_property.splash or material_property.flow => 0.0005f,
        _ => 0f,
    };

    [Description("Rain followed once over a scene, for Over to share between its bodies. None where no property asks for water")]
    public IO<Option<MeshDrainage>> Drained(MeshScene scene)
        => SurfaceMeasure.Water.Properties.Exists(Asks) ? scene.Drainage(Rain with { up = Up }).Map(static found => Some(found)) : IO.pure(Option<MeshDrainage>.None);

    [Description("Measures one body under a window of its atlas, the whole where none is given, to be laid on what was measured of the rest. A drainage followed once over the scene serves every window and every body")]
    public IO<MeasuredSurface> Over(MeshScene scene, int body, MeshAtlas atlas, Option<mesh_window> window = default, Option<MeshDrainage> drainage = default)
        => from known in IO.lift(Fault.Unless(Properties.ForAll(static property => SurfaceMeasure.Items.Any(measure => measure.Properties.Exists(held => held == property))),
               ImagingReason.Missing, Properties))
           let part = window.IfNone(atlas.Whole)
           from extent in IO.lift(PixelExtent.Validated((int)atlas.Raster.width, (int)atlas.Raster.height))
           from size in IO.lift(PixelExtent.Validated((int)part.width, (int)part.height))
           from laid in atlas.Sites(body, part)
           let place = new MeasuredPlace(this, scene, body, atlas, part, extent, size, laid.Sites, drainage)
           from planes in toSeq(SurfaceMeasure.Items).Filter(measure => measure.Properties.Exists(Asks)).TraverseM(measure => measure.Planes(place)).As()
           select new MeasuredSurface(place.Frame(laid.Sites, static site => new Vector4(site.coverage)), UnitsNet.Length.FromMeters(atlas.Pitch),
               planes.Flatten().Filter(plane => Asks(plane.Property)).Strict());

    private bool Asks(material_property property) => Properties.Exists(asked => asked == property);

    [Description("Depth of rain a face looking this way gets with nothing around it, for a unit on open ground. Rain measured on a wall over this is the share its surroundings leave it")]
    public float OpenRain(Vector3 facing) {
        const int Rings = 16;
        const int Turns = 32;
        Vector3 up = Vector3.Normalize(Up);
        Vector3 fall = Rain.fall == Vector3.Zero ? -up : Vector3.Normalize(Rain.fall);
        Vector3 across = Vector3.Normalize(Vector3.Cross(fall, float.Abs(fall.X) < 0.9f ? Vector3.UnitX : Vector3.UnitY));
        Vector3 beside = Vector3.Cross(fall, across);
        return Enumerable.Range(0, Rings * Turns).Average(index => {
            (int ring, int turn) = int.DivRem(index, Turns);
            (float stray, float straight) = float.SinCos(Rain.gusts * float.Sqrt((ring + 0.5f) / Rings));
            (float back, float side) = float.SinCos(float.Tau * (turn + 0.5f) / Turns);
            return float.Max(0f, -Vector3.Dot(facing, (straight * fall) + (stray * ((side * across) + (back * beside)))));
        }) / float.Max(0.1f, -Vector3.Dot(fall, up));
    }
}

internal sealed record MeasuredPlace(
    SurfaceMeasures Asked, MeshScene Scene, int Body, MeshAtlas Atlas, mesh_window Window, PixelExtent Extent, PixelExtent Size, ReadOnlyMemory<mesh_site> Sites, Option<MeshDrainage> Drainage) {
    internal Seq<float> Radii { get; } = Asked.Radii.IfNone(() => Range(0, 4).Map(octave => Atlas.Pitch * MathF.Pow(4f, octave)).ToSeq()).Strict();

    internal PixelFrame Frame<T>(ReadOnlyMemory<T> rows, Func<T, Vector4> lanes)
        => new(new Point((int)Window.x, (int)Window.y), Size, Extent, new PixelContent.Values(), block => {
            Span<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(block);
            ReadOnlySpan<T> values = rows.Span;
            for (int index = 0; index < texels.Length; index++)
                texels[index] = lanes(values[index]);
        });

    internal MeasuredPlane Plane<T>(material_property property, ReadOnlyMemory<T> rows, Func<T, Vector4> lanes) => new(property, Frame(rows, lanes));

    internal IO<Seq<MeasuredPlane>> Lines(mesh_edge_kind kind, material_property property, Func<MeshLinePlanes, ReadOnlyMemory<float>> plane, float sign = 1f)
        => (from lines in use(Scene.Edges(new() { body = (uint)Body, kind = kind, crease = Asked.Crease, gap = Asked.Gap }))
            from read in Atlas.Lines(Scene, Body, lines, Asked.Reach, Asked.Up, Window)
            select Seq(Plane(property, plane(read), value => new Vector4(sign * value)))).Bracket();

    internal IO<MeshWater> Water()
        => (from drainage in Drainage.Match(Some: IO.pure, None: () => use(Scene.Drainage(Asked.Rain with { up = Asked.Up })))
            from water in Atlas.Water(drainage, Body, detail: Asked.Detail, window: Window)
            select water).Bracket();
}

[SmartEnum]
internal sealed partial class SurfaceMeasure {
    public static readonly SurfaceMeasure Curvature = new(among: false, [material_property.convexity], static at => at.Atlas.Curvature(at.Radii, detail: at.Asked.Detail, window: at.Window)
        .Map(planes => at.Radii.Zip(planes, (radius, rows) => at.Plane(material_property.convexity, rows, static bend => new Vector4(bend, 0f, 0f)) with { Radius = radius }).Strict()));
    public static readonly SurfaceMeasure Arris = new(among: false, [material_property.edge_distance], static at =>
        at.Lines(mesh_edge_kind.convex, material_property.edge_distance, static read => read.Distances, sign: -1f));
    public static readonly SurfaceMeasure Corner = new(among: false, [material_property.corner_distance], static at =>
        at.Lines(mesh_edge_kind.concave, material_property.corner_distance, static read => read.Distances));
    public static readonly SurfaceMeasure Boundary = new(among: false, [material_property.boundary_distance], static at =>
        at.Lines(mesh_edge_kind.boundary, material_property.boundary_distance, static read => read.Distances));
    public static readonly SurfaceMeasure Thickness = new(among: false, [material_property.thickness], static at => at.Atlas.Thickness(at.Asked.Depth, at.Asked.Detail, at.Window)
        .Map(rows => Seq(at.Plane(material_property.thickness, rows, static depth => new Vector4(depth)))));
    public static readonly SurfaceMeasure Facing = new(among: false, [material_property.facing], static at => at.Scene.Facing(at.Sites, at.Asked.Up)
        .Map(rows => Seq(at.Plane(material_property.facing, rows, static facing => facing with { W = 0f }))));
    public static readonly SurfaceMeasure Contact = new(among: true, [material_property.contact], static at =>
        from places in at.Scene.Positions(at.Sites)
        from nearest in at.Scene.Nearest(MemoryMarshal.ToEnumerable(places).Select(static place => new Vector3(place.X, place.Y, place.Z)).ToArray(), at.Asked.Reach, except: at.Body)
        select Seq(at.Plane(material_property.contact, nearest.Distances, static distance => new Vector4(distance))));
    public static readonly SurfaceMeasure Foot = new(among: true, [material_property.contact_height], static at =>
        at.Lines(mesh_edge_kind.contact, material_property.contact_height, static read => read.Heights));
    public static readonly SurfaceMeasure Sky = new(among: true, [material_property.sky, material_property.visibility], static at =>
        at.Atlas.Openness(at.Scene, at.Body, at.Asked.Sky with { toward = at.Asked.Up, reach = at.Asked.Reach, space = mesh_space.raster }, at.Asked.Detail, at.Window).Map(found => Seq(
            at.Plane(material_property.sky, found.Open, static open => open with { W = 0f }),
            at.Plane(material_property.visibility, found.Open, static open => new Vector4(open.W)))));
    public static readonly SurfaceMeasure Water = new(among: true, [material_property.rain, material_property.splash, material_property.flow], static at =>
        at.Water().Map(water => Seq(
            at.Plane(material_property.rain, water.Arriving, static depth => new Vector4(depth)),
            at.Plane(material_property.splash, water.Splash, static depth => new Vector4(depth)),
            at.Plane(material_property.flow, water.Runoff, static flow => new Vector4(flow, 0f, 0f)))));

    public bool Among { get; }

    public Seq<material_property> Properties { get; }

    [UseDelegateFromConstructor]
    internal partial IO<Seq<MeasuredPlane>> Planes(MeasuredPlace at);
}
