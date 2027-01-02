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

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SurfaceMeasures(params Seq<MaterialProperty> Properties) {
    private static readonly Seq<MaterialProperty> s_weathering = [
        MaterialProperty.Convexity, MaterialProperty.Sky, MaterialProperty.Visibility, MaterialProperty.Facing, MaterialProperty.Rain, MaterialProperty.Splash, MaterialProperty.Flow,
    ];

    public static Seq<MaterialProperty> All { get; } = toSeq(SurfaceMeasure.Items).Bind(static measure => measure.Properties).Strict();

    public Vector3 Up { get; init; } = Vector3.UnitZ;
    public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromMeters(10d);
    public UnitsNet.Length Gap { get; init; } = MeshEdgeSearch.Default.Gap;
    public UnitsNet.Angle Crease { get; init; } = MeshEdgeSearch.Default.Crease;
    public Option<Seq<UnitsNet.Length>> Radii { get; init; }
    public float CurvatureError { get; init; } = 0.02f;
    public float WaterError { get; init; } = 0.0005f;
    public MeshOpenness Sky { get; init; } = MeshOpenness.Default;
    public MeshThickness Depth { get; init; } = MeshThickness.Default;
    public MeshRain Rain { get; init; } = MeshRain.Default;
    public UnitsNet.Length Detail { get; init; }

    public UInt128 Digest => ContentKeys.Of(nameof(SurfaceMeasures), hash => {
        hash.Vector(Up).Single((float)Reach.Meters).Single((float)Gap.Meters).Single((float)Crease.Radians).Single((float)Detail.Meters)
            .Single(CurvatureError).Single(WaterError).Optional(Radii, static (key, rows) => key.Rows(rows, static (value, radius) => value.Single((float)radius.Meters)));
        hash.Append(Sky);
        hash.Append(Depth);
        hash.Append(Rain);
        return hash;
    });

    public static Seq<MaterialProperty> Reads(MaterialDesign design)
        => (s_weathering + design.Fields.Choose(static field => field.Record<material_reading>()).Map(static reading => reading.property)
            .Filter(static property => All.Exists(known => known == property))).Distinct().Strict();

    public static bool ReadsNeighbors(MaterialProperty property) => SurfaceMeasure.Items.Any(measure => measure.Among && measure.Properties.Exists(held => held == property));

    public float Error(MaterialProperty property) => property switch {
        MaterialProperty.Sky or MaterialProperty.Visibility => Sky.Error,
        MaterialProperty.Contact or MaterialProperty.ContactHeight => (float)Gap.Meters,
        MaterialProperty.Rain or MaterialProperty.Splash or MaterialProperty.Flow => WaterError,
        _ => 0f,
    };

    public IO<Option<MeshDrainage>> Drained(MeshScene scene)
        => SurfaceMeasure.Water.Properties.Exists(Asks) ? scene.Drainage(Rain with { Up = Up }).Map(static found => Some(found)) : IO.pure(Option<MeshDrainage>.None);

    public IO<MeasuredSurface> Over(MeshScene scene, int body, MeshAtlas atlas, Option<Rectangle> window = default, Option<MeshDrainage> drainage = default)
        => from known in IO.lift(Fault.Unless(Properties.ForAll(static property => All.Exists(held => held == property)),
               ImagingReason.Missing, Properties))
           let part = window.IfNone(atlas.Whole)
           from extent in IO.lift(PixelExtent.Validated(atlas.Size.Width, atlas.Size.Height))
           from size in IO.lift(PixelExtent.Validated(part.Width, part.Height))
           from indexed in IO.lift(Fault.Unless(body >= 0, MaterialReason.Outside, body))
           let index = (uint)body
           let texels = new MeshPlaces.Texels(atlas) { Among = (scene, index), Window = part, Detail = Detail }
           from ground in texels.Surface(MeshRows.Positions | (Asks(MaterialProperty.Facing) ? MeshRows.Facings : MeshRows.None), up: Up)
           let place = new MeasuredPlace(this, scene, index, atlas, texels, ground, part, extent, size, drainage)
           from planes in toSeq(SurfaceMeasure.Items).Filter(measure => measure.Properties.Exists(Asks)).MapM(measure => measure.Planes(place))
           select new MeasuredSurface(place.Frame(ground.Positions, static at => new Vector4(at.W)), atlas.Pitch,
               planes.Flatten().Strict());

    public IO<MaterialDomain.Object> Domain(MaterialProgram program, Seq<MeshBody> bodies, int body, PixelExtent extent, Option<PixelExtent> measured = default) {
        PixelExtent size = measured.IfNone(extent);
        Seq<UnitsNet.Length> radii = program.Radii;
        SurfaceMeasures asked = this with { Properties = Reads(program.Design).Filter(property => property is not MaterialProperty.Convexity || !radii.IsEmpty).Strict(), Radii = Some(radii) };
        return from indexed in IO.lift(Fault.Unless(body >= 0 && body < bodies.Count, MaterialReason.Outside, body))
               from found in (from made in MeshShape.Prepared(bodies)
                              from shapes in made.MapM(static shape => use(() => shape))
                              from scene in use(MeshScene.Of(shapes.Map(static shape => new MeshPlacement(shape)).Strict(), shapes[body].Origin))
                              from atlas in use(shapes[body].Atlas(new Size(size.Width, size.Height)))
                              from surface in asked.Over(scene, body, atlas)
                              select surface).Bracket()
               from laid in use(MaterialAtlas.Of(program.Library, bodies[body], extent))
               from supplies in found.Supplies(program.Library, reach: (float)Reach.Meters)
               select new MaterialDomain.Object(laid) {
                   Turn = Vector3.Normalize(Up) switch {
                       { Y: > 0.99999f } => Quaternion.CreateFromAxisAngle(Vector3.UnitX, float.Pi),
                       var up => Quaternion.Normalize(new Quaternion(Vector3.Cross(up, -Vector3.UnitY), 1f - up.Y)),
                   },
                   Surroundings = new() { Supplies = supplies },
               };
    }

    internal bool Asks(MaterialProperty property) => Properties.Exists(asked => asked == property);
}

internal sealed record MeasuredPlace(
    SurfaceMeasures Asked, MeshScene Scene, uint Body, MeshAtlas Atlas, MeshPlaces Texels, MeshSurface Ground, Rectangle Window, PixelExtent Extent, PixelExtent Size, Option<MeshDrainage> Drainage) {
    internal Seq<UnitsNet.Length> Radii { get; } = Asked.Radii.IfNone(() => toSeq(Range(0, 4)).Map(octave => Atlas.Pitch * (1 << (2 * octave)))).Strict();

    internal PixelFrame Frame<T>(ReadOnlyMemory<T> rows, Func<T, Vector4> lanes)
        => new(Window.Location, Size, Extent, new PixelContent.Values(), index => lanes(rows.Span[index]));

    internal MeasuredPlane Plane<T>(MaterialProperty property, ReadOnlyMemory<T> rows, Func<T, Vector4> lanes) => new(property, Frame(rows, lanes));

    internal IO<MeshWater> Water(MeshRows wanted)
        => Drainage.Match(Some: IO.pure, None: () => use(Scene.Drainage(Asked.Rain with { Up = Asked.Up })))
            .Bind(drainage => Texels.Water(drainage, wanted, Asked.WaterError)).Bracket();
}

[SmartEnum]
internal sealed partial class SurfaceMeasure {
    public static readonly SurfaceMeasure Curvature = new(among: false, [MaterialProperty.Convexity], static at => at.Texels.Curvature(at.Radii, at.Asked.CurvatureError)
        .Map(planes => at.Radii.Zip(planes, (radius, rows) => at.Plane(MaterialProperty.Convexity, rows.Bends, static bend => new Vector4(bend, 0f, 0f)) with { Radius = (float)radius.Meters }).Strict()));

    public static readonly SurfaceMeasure Arris = Edge(MaterialProperty.EdgeDistance, MeshEdgeKind.Convex, sign: -1f);
    public static readonly SurfaceMeasure Corner = Edge(MaterialProperty.CornerDistance, MeshEdgeKind.Concave);
    public static readonly SurfaceMeasure Boundary = Edge(MaterialProperty.BoundaryDistance, MeshEdgeKind.Boundary);

    public static readonly SurfaceMeasure Thickness = new(among: false, [MaterialProperty.Thickness], static at => at.Texels.Thickness(at.Asked.Depth)
        .Map(rows => Seq(at.Plane(MaterialProperty.Thickness, rows.Depths, static depth => new Vector4(depth)))));

    public static readonly SurfaceMeasure Facing = new(among: false, [MaterialProperty.Facing], static at =>
        IO.pure(Seq(at.Plane(MaterialProperty.Facing, at.Ground.Facings, static facing => facing with { W = 0f }))));

    public static readonly SurfaceMeasure Contact = new(among: true, [MaterialProperty.Contact], static at =>
        at.Scene.Nearest(MemoryMarshal.ToEnumerable(at.Ground.Positions).Select(static place => new Vector3(place.X, place.Y, place.Z)).ToArray(), at.Asked.Reach, except: at.Body, wanted: MeshRows.Distances)
            .Map(nearest => Seq(at.Plane(MaterialProperty.Contact, nearest.Distances, static distance => new Vector4(distance)))));

    public static readonly SurfaceMeasure Foot = Edge(MaterialProperty.ContactHeight, MeshEdgeKind.Contact);

    public static readonly SurfaceMeasure Sky = Shared(
        static (at, wanted) => at.Texels.Openness(at.Asked.Sky with { Toward = at.Asked.Up, Reach = at.Asked.Reach, Space = MeshSpace.Raster }, wanted).Map(static rows => rows.Open),
        (MaterialProperty.Sky, MeshRows.Open, static (at, property, rows) => at.Plane(property, rows, static open => open with { W = 0f })),
        (MaterialProperty.Visibility, MeshRows.Open, static (at, property, rows) => at.Plane(property, rows, static open => new Vector4(open.W))));

    public static readonly SurfaceMeasure Water = Shared(static (at, wanted) => at.Water(wanted),
        (MaterialProperty.Rain, MeshRows.Arriving | MeshRows.Unsheltered, static (at, property, rows) => at.Plane(property, rows.Share, static value => new Vector4(value))),
        (MaterialProperty.Splash, MeshRows.Splash, static (at, property, rows) => at.Plane(property, rows.Splash, static value => new Vector4(value))),
        (MaterialProperty.Flow, MeshRows.Runoff, static (at, property, rows) => at.Plane(property, rows.Runoff, static flow => new Vector4(flow, 0f, 0f))));

    public bool Among { get; }
    public Seq<MaterialProperty> Properties { get; }

    [UseDelegateFromConstructor]
    internal partial IO<Seq<MeasuredPlane>> Planes(MeasuredPlace at);

    private static SurfaceMeasure Edge(MaterialProperty property, MeshEdgeKind kind, float sign = 1f) {
        bool contact = kind is MeshEdgeKind.Contact;
        return new(contact, [property], at =>
            (from lines in use(at.Scene.Edges(new MeshEdgeSearch { Body = at.Body, Kind = kind, Crease = at.Asked.Crease, Gap = at.Asked.Gap }))
             from read in at.Texels.Nearest(lines, at.Asked.Reach, contact ? MeshRows.Heights : MeshRows.Distances, at.Asked.Up)
             select Seq(at.Plane(property, contact ? read.Heights : read.Distances, value => new Vector4(sign * value)))).Bracket());
    }

    private static SurfaceMeasure Shared<T>(Func<MeasuredPlace, MeshRows, IO<T>> read,
        params Seq<(MaterialProperty Property, MeshRows Rows, Func<MeasuredPlace, MaterialProperty, T, MeasuredPlane> Plane)> fields)
        => new(among: true, fields.Map(static field => field.Property), at => {
            Seq<(MaterialProperty Property, MeshRows Rows, Func<MeasuredPlace, MaterialProperty, T, MeasuredPlane> Plane)> selected = fields.Filter(field => at.Asked.Asks(field.Property)).Strict();
            return read(at, selected.Fold(MeshRows.None, static (rows, field) => rows | field.Rows))
                .Map(values => selected.Map(field => field.Plane(at, field.Property, values)).Strict());
        });
}
