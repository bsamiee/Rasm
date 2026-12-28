using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Materials.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SurfaceMeasures(params Seq<material_property> Properties) {
    private static readonly Seq<material_property> s_weathering = [
        material_property.convexity, material_property.sky, material_property.visibility, material_property.facing, material_property.rain, material_property.splash, material_property.flow,
    ];

    [Description("Every property a mesh can be asked for")]
    public static Seq<material_property> All { get; } = toSeq(SurfaceMeasure.Items).Bind(static measure => measure.Properties).Strict();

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

    [Description("Properties a design reads from an object: those that weather it, and whatever its controls follow. Measure at least these")]
    public static Seq<material_property> Reads(MaterialDesign design)
        => (s_weathering + design.Fields.Choose(static field => field.Record<material_reading>()).Map(static reading => reading.property)
            .Filter(static property => All.Exists(known => known == property))).Distinct().Strict();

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
        => from known in IO.lift(Fault.Unless(Properties.ForAll(static property => All.Exists(held => held == property)),
               ImagingReason.Missing, Properties))
           let part = window.IfNone(atlas.Whole)
           from extent in IO.lift(PixelExtent.Validated((int)atlas.Raster.width, (int)atlas.Raster.height))
           from size in IO.lift(PixelExtent.Validated((int)part.width, (int)part.height))
           let texels = new MeshPlaces.Texels(atlas) { Among = (scene, body), Window = part, Detail = Detail }
           from ground in texels.Surface(MeshRows.Positions | (Asks(material_property.facing) ? MeshRows.Facings : MeshRows.None), up: Up)
           let place = new MeasuredPlace(this, scene, body, atlas, texels, ground, part, extent, size, drainage)
           from planes in toSeq(SurfaceMeasure.Items).Filter(measure => measure.Properties.Exists(Asks)).MapM(measure => measure.Planes(place))
           select new MeasuredSurface(place.Frame(ground.Positions, static at => new Vector4(at.W)), UnitsNet.Length.FromMeters(atlas.Pitch),
               planes.Flatten().Filter(plane => Asks(plane.Property)).Strict());

    // --- [FORMING]

    [Description("""
        One of several bodies as a design forms on it among the others, laid flat by its texture coordinates and upright in the material. What the design reads is measured: the shelter, rain, edges and
        curves of the body. The measuring can be coarser than the maps, whose size it takes where it is omitted. Its textures last as long as the scope that asks, and a raster keeps them for itself
        """)]
    public IO<MaterialDomain.Object> Domain(MaterialProgram program, Seq<MeshBody> bodies, int body, PixelExtent extent, Option<PixelExtent> measured = default) {
        PixelExtent size = measured.IfNone(extent);
        Seq<float> radii = program.Radii.Map(static radius => (float)radius.Meters).Strict();
        SurfaceMeasures asked = this with { Properties = Reads(program.Design).Filter(property => property is not material_property.convexity || !radii.IsEmpty).Strict(), Radii = Some(radii) };
        return from found in (from made in MeshShape.Prepared(bodies)
                              from shapes in made.MapM(static shape => use(() => shape))
                              from scene in use(MeshScene.Of(shapes.Map(static shape => new MeshPlacement(shape)).Strict()))
                              from atlas in use(shapes[body].Atlas(new mesh_raster { slot = uint.MaxValue, width = (uint)size.Width, height = (uint)size.Height }))
                              from surface in asked.Over(scene, body, atlas)
                              select surface).Bracket()
               from laid in use(MaterialAtlas.Of(program.Library, bodies[body], extent))
               from supplies in found.Supplies(program.Library, reach: Reach)
               select new MaterialDomain.Object(laid) { Turn = Upright, Surroundings = new() { Supplies = supplies } };
    }

    [Description("Turns the way up into that of a material, whose y runs down")]
    private Quaternion Upright => Vector3.Normalize(Up) switch {
        { Y: > 0.99999f } => Quaternion.CreateFromAxisAngle(Vector3.UnitX, float.Pi),
        var up => Quaternion.Normalize(new Quaternion(Vector3.Cross(up, -Vector3.UnitY), 1f - up.Y)),
    };

    private bool Asks(material_property property) => Properties.Exists(asked => asked == property);
}

internal sealed record MeasuredPlace(
    SurfaceMeasures Asked, MeshScene Scene, int Body, MeshAtlas Atlas, MeshPlaces Texels, MeshSurface Ground, mesh_window Window, PixelExtent Extent, PixelExtent Size, Option<MeshDrainage> Drainage) {
    internal Seq<float> Radii { get; } = Asked.Radii.IfNone(() => Range(0, 4).Map(octave => Atlas.Pitch * MathF.Pow(4f, octave)).ToSeq()).Strict();

    internal PixelFrame Frame<T>(ReadOnlyMemory<T> rows, Func<T, Vector4> lanes)
        => new(new Point((int)Window.x, (int)Window.y), Size, Extent, new PixelContent.Values(), block => {
            Span<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(block);
            ReadOnlySpan<T> values = rows.Span;
            for (int index = 0; index < texels.Length; index++)
                texels[index] = lanes(values[index]);
        });

    internal MeasuredPlane Plane<T>(material_property property, ReadOnlyMemory<T> rows, Func<T, Vector4> lanes) => new(property, Frame(rows, lanes));

    internal IO<Seq<MeasuredPlane>> Lines(mesh_edge_kind kind, material_property property, Func<MeshLineReadings, ReadOnlyMemory<float>> plane, float sign = 1f)
        => (from lines in use(Scene.Edges(new() { body = (uint)Body, kind = kind, crease = Asked.Crease, gap = Asked.Gap }))
            from read in Texels.Nearest(lines, Asked.Reach, Asked.Up)
            select Seq(Plane(property, plane(read), value => new Vector4(sign * value)))).Bracket();

    internal IO<MeshWater> Water()
        => (from drainage in Drainage.Match(Some: IO.pure, None: () => use(Scene.Drainage(Asked.Rain with { up = Asked.Up })))
            from water in Texels.Water(drainage)
            select water).Bracket();
}

[SmartEnum]
internal sealed partial class SurfaceMeasure {
    public static readonly SurfaceMeasure Curvature = new(among: false, [material_property.convexity], static at => at.Texels.Curvature(at.Radii)
        .Map(planes => at.Radii.Zip(planes, (radius, rows) => at.Plane(material_property.convexity, rows.Bends, static bend => new Vector4(bend, 0f, 0f)) with { Radius = radius }).Strict()));
    public static readonly SurfaceMeasure Arris = new(among: false, [material_property.edge_distance], static at =>
        at.Lines(mesh_edge_kind.convex, material_property.edge_distance, static read => read.Distances, sign: -1f));
    public static readonly SurfaceMeasure Corner = new(among: false, [material_property.corner_distance], static at =>
        at.Lines(mesh_edge_kind.concave, material_property.corner_distance, static read => read.Distances));
    public static readonly SurfaceMeasure Boundary = new(among: false, [material_property.boundary_distance], static at =>
        at.Lines(mesh_edge_kind.boundary, material_property.boundary_distance, static read => read.Distances));
    public static readonly SurfaceMeasure Thickness = new(among: false, [material_property.thickness], static at => at.Texels.Thickness(at.Asked.Depth)
        .Map(rows => Seq(at.Plane(material_property.thickness, rows.Depths, static depth => new Vector4(depth)))));
    public static readonly SurfaceMeasure Facing = new(among: false, [material_property.facing], static at =>
        IO.pure(Seq(at.Plane(material_property.facing, at.Ground.Facings, static facing => facing with { W = 0f }))));
    public static readonly SurfaceMeasure Contact = new(among: true, [material_property.contact], static at =>
        at.Scene.Nearest(MemoryMarshal.ToEnumerable(at.Ground.Positions).Select(static place => new Vector3(place.X, place.Y, place.Z)).ToArray(), at.Asked.Reach, except: at.Body)
            .Map(nearest => Seq(at.Plane(material_property.contact, nearest.Distances, static distance => new Vector4(distance)))));
    public static readonly SurfaceMeasure Foot = new(among: true, [material_property.contact_height], static at =>
        at.Lines(mesh_edge_kind.contact, material_property.contact_height, static read => read.Heights));
    public static readonly SurfaceMeasure Sky = new(among: true, [material_property.sky, material_property.visibility], static at =>
        at.Texels.Openness(at.Asked.Sky with { toward = at.Asked.Up, reach = at.Asked.Reach, space = mesh_space.raster }).Map(found => Seq(
            at.Plane(material_property.sky, found.Open, static open => open with { W = 0f }),
            at.Plane(material_property.visibility, found.Open, static open => new Vector4(open.W)))));
    public static readonly SurfaceMeasure Water = new(among: true, [material_property.rain, material_property.splash, material_property.flow], static at =>
        at.Water().Map(water => Seq(
            at.Plane(material_property.rain, water.Share, static share => new Vector4(share)),
            at.Plane(material_property.splash, water.Splash, static depth => new Vector4(depth)),
            at.Plane(material_property.flow, water.Runoff, static flow => new Vector4(flow, 0f, 0f)))));

    public bool Among { get; }

    public Seq<material_property> Properties { get; }

    [UseDelegateFromConstructor]
    internal partial IO<Seq<MeasuredPlane>> Planes(MeasuredPlace at);
}
