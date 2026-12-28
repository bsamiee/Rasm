using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.Materials.Meshes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Where a chart is written for the stages of a design, row by row from the top left and as large as the chart. Textures the CPU writes in place take no copy beside them")]
public sealed record ChartRows(
    [property: Description("Point of the material in meters, x along its courses and y down. W is the share of the texel the chart covers, and below 0 where the surface goes on past its border")]
    Func<Span2D<Vector4>> Points,
    [property: Description("Largest and smallest convexity of the object in 1/m, then the open share of its sky")] Func<Span2D<Vector4>> Shape,
    [property: Description("Rain against the same face in the open, and the share of falling matter")] Func<Span2D<Vector2>> Supply);

[Description("One flat or smoothly curved piece of an object, upright, with its place in the picture of the whole")]
public sealed record LaidChart(
    [property: Description("Changes when anything that forms the chart does, and never because of another chart")] UInt128 Identity,
    Rectangle Window, PixelExtent Extent, [property: Description("Writes every texel of these rows")] Func<ChartRows, IO<Unit>> Write) {
    [Description("Strokes painted on the object, where the chart sees them. One round a corner lies behind it at its true distance")]
    public HashMap<string, Seq<field_waypoint>> Strokes { get; init; }
}

[Description("A measured object with the place of every spot of it in a material, as a finish lies on it")]
[SupportedOSPlatform("macos")]
public sealed record LaidObject {
    private const int Largest = 1 << 14;
    private const int Margin = 3;

    [Description("Properties a design reads from the object. Measure at least these")]
    public static Seq<material_property> Reads { get; } = [material_property.convexity, material_property.visibility, material_property.rain];

    private sealed record Ground(Vector2[] Shares, Seq<ReadOnlyMemory2D<float>> Planes);

    private readonly MeshBody _body;
    private readonly double _meters;
    private readonly ImmutableArray<Vector2> _places;
    private readonly ImmutableArray<Vector3> _facings;
    private readonly SurfaceMeasures _measures;

    public MeasuredObject Measured { get; }

    public KeptUnits Units { get; }

    public PaintedStrokes Strokes { get; }

    [Description("Size of the object over that of the material it shows")]
    public double Scale { get; }

    public UInt128 Digest { get; }

    [Description("Changes when a face takes another place in the maps")]
    public UInt128 Sheet { get; }

    private LaidObject(
        MeasuredObject measured, KeptUnits units, PaintedStrokes strokes, double scale, SurfaceMeasures measures, double meters, ImmutableArray<Vector2> places, ImmutableArray<Vector3> facings) {
        MeshBody body = SurfaceMeasurement.Body(measured.Mesh, Transform.Identity, meters);
        (Measured, Units, Strokes, Scale, _measures, _meters, _body, _places, _facings) = (measured, units, strokes, scale, measures, meters, body, places, facings);
        Point3d middle = measured.Mesh.GetBoundingBox(accurate: false).Center;
        Sheet = ContentKeys.Of(nameof(Sheet), hash => hash.Number(middle.X).Number(middle.Y).Number(middle.Z).Bytes(MemoryMarshal.AsBytes(body.Positions.Span))
            .Bytes(MemoryMarshal.AsBytes(body.Coordinates.Values.Span)).Bytes(MemoryMarshal.AsBytes(body.Triangles.Span)));
        Digest = ContentKeys.Of(nameof(LaidObject), hash => Reads.Fold(
            Stated(hash).Bytes(MemoryMarshal.AsBytes(places.AsSpan())).Bytes(MemoryMarshal.AsBytes(body.Coordinates.Values.Span)).Bytes(MemoryMarshal.AsBytes(body.Triangles.Span)),
            (held, property) => measured.Surface.Planes.Filter(plane => plane.Property == property).Fold(held, static (rows, plane) => rows.Single(plane.Radius).Bytes(MemoryMarshal.AsBytes(plane.Values.Block)))));
    }

    private XxHash128 Stated(XxHash128 hash)
        => hash.Number(Measured.Surface.Texel.Meters.ToDouble()).Number(Scale).Integer(Strokes.Digest).Integer(Units.Seed.To()).Rows(Units.Rows, static (rows, row) =>
            Placed(Placed(rows, row.Place), row.Drawn).Integer(row.Seed.To()).Rows(row.Lot.ToSeq(), static (lots, lot) => lots.Integer(lot.Number).Text(lot.Name.IfNone(""))));

    private static XxHash128 Placed(XxHash128 hash, LayoutPlace place) => hash.Integer(place.Along).Integer(place.Course).Integer(place.Leaf);

    // --- [LAYING]

    public static IO<LaidObject> Of(RhinoDoc doc, MaterialFinish finish, MeasuredObject measured, SurfaceMeasures measures)
        => from units in DocumentUnits.Read(doc)
           from kept in KeptUnits.Read(doc, new MaterialTarget.Pieces(Seq(measured.Path)))
           from held in IO.lift(kept.Head.ToFin(Fault.Of(RhinoReason.Missing, measured.Path)))
           from painted in PaintedStrokes.Record.Read([held.Placed])
           let points = measured.Mesh.Vertices.ToPoint3dArray()
           let triangles = measured.Mesh.Faces.ToIntArray(asTriangles: true)
           from shares in Shares(doc, finish, measured, held.Placed.Object, points, triangles)
           let repeat = finish.Formed.Meters.ToDouble()
           select new LaidObject(measured, held.Units, new PaintedStrokes(painted[0].Value), finish.Scale, measures, Quantities.From(1d, units.Length).Meters.ToDouble(),
               [.. shares.Map(share => new Vector2((float)(share.X * repeat), (float)((1d - share.Y) * repeat)))],
               [.. triangles.Chunk(3).Select(corners => Facing(measured.Placement, points[corners[0]], points[corners[1]], points[corners[2]]))]);

    private static Vector3 Facing(Transform placement, Point3d a, Point3d b, Point3d c) {
        Vector3d facing = Vector3d.CrossProduct(placement * (b - a), placement * (c - a)) * double.Sign(placement.Determinant);
        return facing.Unitize() ? new Vector3((float)facing.X, (float)facing.Y, (float)facing.Z) : Vector3.Zero;
    }

    [Description("Coordinates of the finish at each corner, counted in repeats. A triangle is read inside its borders, as two faces that share an edge can lie in different places of the material")]
    private static IO<Seq<Point3d>> Shares(RhinoDoc doc, MaterialFinish finish, MeasuredObject measured, RhinoObject wearer, Point3d[] points, int[] triangles) {
        const double Inset = 0.1d;
        Transform standing = finish.IsMapped ? Transform.Identity : measured.Placement;
        Seq<(Point3d, Vector3d)> samples = toSeq(triangles.Chunk(3)).Bind(corners => {
            Seq<Point3d> at = toSeq(corners).Map(corner => standing * points[corner]).Strict();
            Vector3d sum = (Vector3d)at[0] + (Vector3d)at[1] + (Vector3d)at[2];
            Vector3d normal = Vector3d.CrossProduct(at[1] - at[0], at[2] - at[0]) * double.Sign(standing.Determinant);
            _ = normal.Unitize();
            return at.Map(corner => (Point3d.Origin + ((1d - (3d * Inset)) * (Vector3d)corner) + (Inset * sum), normal)).Strict();
        }).Strict();
        return (from placement in finish.IsMapped
                    ? TexturePlacement.Read(wearer).Bind(held => IO.lift(held.Find(row => row.Channel == finish.MappingChannel).ToFin(Fault.Of(RhinoReason.Missing, finish.MappingChannel))))
                    : TexturePlacement.WorldBox().Map(static mapping => new TexturePlacement(1, mapping))
                from local in IO.lift(() => finish.Projected(finish.Formed).Local(doc)).OnMainThread
                from found in placement.Evaluate(samples)
                select toSeq(found.Chunk(3)).Bind(read => {
                    Seq<Vector3d> inner = toSeq(read).Map(row => (Vector3d)(local * row.Texture)).Strict();
                    Vector3d sum = inner[0] + inner[1] + inner[2];
                    return inner.Map(at => Point3d.Origin + ((at - (Inset * sum)) / (1d - (3d * Inset)))).Strict();
                }).Strict()).Bracket();
    }

    // --- [CHARTS]

    [Description("Largest picture with no side longer than this, at the size it was measured or larger. A texel keeps it from getting finer than that width on the object")]
    public Fin<PixelExtent> Extent(int side, Option<UnitsNet.Length> texel = default) {
        PixelExtent measured = Measured.Surface.Coverage.Extent;
        int finest = int.Max(1, int.Min(side, Largest) / int.Max(measured.Width, measured.Height));
        int finer = texel.Map(width => int.Clamp(int.CreateSaturating(double.Ceiling((Measured.Surface.Texel.Meters / width.Meters).ToDouble() - 1e-6d)), 1, finest)).IfNone(finest);
        return PixelExtent.Validated(finer * measured.Width, finer * measured.Height);
    }

    [Description("Width of one texel in the material, for a picture of this size")]
    public UnitsNet.Length Texel(PixelExtent extent)
        => UnitsNet.Length.FromMeters(Quantities.Exact(Measured.Surface.Texel.Meters.ToDouble() * Measured.Surface.Coverage.Extent.Width / (extent.Width * Scale)));

    [Description("Forms every chart by itself and lays them side by side, so one that did not change can be answered from an earlier forming")]
    public IO<MaterialMaps> Formed(PixelExtent extent, Func<LaidChart, IO<MaterialMaps>> form) {
        PixelExtent measured = Measured.Surface.Coverage.Extent;
        int finer = extent.Width / measured.Width;
        return (from whole in IO.lift(Fault.Unless(finer > 0 && (extent.Width, extent.Height) == (finer * measured.Width, finer * measured.Height), RhinoReason.Mismatched, (extent, measured)))
                from shapes in Scopes.Acquired(MeshShape.Prepared([_body]), static made => IO.lift(() => made.Iter(static shape => shape.Dispose())))
                from coarse in Scopes.Acquired(shapes[0].Atlas(new() { slot = uint.MaxValue, width = (uint)measured.Width, height = (uint)measured.Height, reach = Margin }))
                from fine in Scopes.Acquired(shapes[0].Atlas(new() { slot = uint.MaxValue, width = (uint)extent.Width, height = (uint)extent.Height, reach = (uint)(finer * Margin) }))
                from read in coarse.Sites(0)
                from ground in IO.lift(() => Reading(measured))
                from parts in Windows(read.Charts, measured).MapM(window =>
                    from faces in IO.lift(() => Faces(ground, window))
                    let open = Open(ground, faces)
                    let place = new Rectangle(finer * window.X, finer * window.Y, finer * window.Width, finer * window.Height)
                    from size in IO.lift(PixelExtent.Validated(place.Width, place.Height))
                    from identity in Identity(ground, coarse, window, open, size)
                    from maps in form(new LaidChart(identity, place, size, rows => Written(ground, fine, finer, window, open, rows)) {
                        Strokes = Strokes.Rows.IsEmpty ? [] : Strokes.On(Placing(faces)),
                    })
                    select (place, maps))
                from laid in IO.lift(() => MaterialMaps.Laid(extent, new MapPlacement.Unwrapped(Pitch: Some(Texel(extent))), parts))
                select laid).Bracket();
    }

    private IO<UInt128> Identity(Ground ground, MeshAtlas atlas, Rectangle window, float open, PixelExtent size)
        => from held in IO.lift(() => (Points: new Vector4[window.Width * window.Height], Shape: new Vector4[window.Width * window.Height], Supply: new Vector2[window.Width * window.Height]))
           from written in Written(ground, atlas, 1, window, open, new ChartRows(
               () => new Span2D<Vector4>(held.Points, window.Height, window.Width), () => new Span2D<Vector4>(held.Shape, window.Height, window.Width), () => new Span2D<Vector2>(held.Supply, window.Height, window.Width)))
           select ContentKeys.Of(nameof(LaidChart), hash => Stated(hash).Integer(size.Width).Integer(size.Height)
               .Bytes(MemoryMarshal.AsBytes(held.Points.AsSpan())).Bytes(MemoryMarshal.AsBytes(held.Shape.AsSpan())).Bytes(MemoryMarshal.AsBytes(held.Supply.AsSpan())));

    private static Seq<Rectangle> Windows(ReadOnlyMemory<uint> charts, PixelExtent extent)
        => toSeq(Enumerable.Range(0, charts.Length).Where(index => charts.Span[index] > 0u)
            .AggregateBy(index => charts.Span[index], static _ => Rectangle.Empty, (held, index) => {
                Rectangle texel = new(index % extent.Width, index / extent.Width, 1, 1);
                return held.IsEmpty ? texel : Rectangle.Union(held, texel);
            }).Select(row => Rectangle.Intersect(Rectangle.Inflate(row.Value, Margin, Margin), new Rectangle(0, 0, extent.Width, extent.Height)))).Strict();

    private static int[] Faces(Ground ground, Rectangle window)
        => [.. Enumerable.Range(0, ground.Shares.Length / 3).Where(face => {
            Vector2 middle = (ground.Shares[3 * face] + ground.Shares[(3 * face) + 1] + ground.Shares[(3 * face) + 2]) / 3f;
            return window.Contains((int)middle.X, (int)middle.Y);
        })];

    // --- [STROKES]

    [Description("Takes a point of the model to the material by the nearest triangle of a chart, as if that triangle went on without end")]
    private Func<Point3d, Vector3> Placing(int[] faces) {
        Transform back = Measured.Placement.TryGetInverse(out Transform inverse) ? inverse : Transform.Identity;
        Point3d[] points = Measured.Mesh.Vertices.ToPoint3dArray();
        int[] corners = Measured.Mesh.Faces.ToIntArray(asTriangles: true);
        double meters = _meters / Scale;
        return place => {
            Point3d at = back * place;
            (int face, double along, double beside, double above, _) = faces.Select(row => {
                Point3d origin = points[corners[3 * row]];
                (Vector3d first, Vector3d second, Vector3d away) = (points[corners[(3 * row) + 1]] - origin, points[corners[(3 * row) + 2]] - origin, at - origin);
                Vector3d normal = Vector3d.CrossProduct(first, second);
                double area = normal.SquareLength;
                (double s, double t) = (Vector3d.CrossProduct(away, second) * normal / area, Vector3d.CrossProduct(first, away) * normal / area);
                (double u, double v) = (double.Clamp(s, 0d, 1d), double.Clamp(t, 0d, 1d));
                double over = double.Max(1d, u + v);
                return (Face: row, Along: s, Beside: t, Above: away * normal / double.Sqrt(area), Past: (away - ((u / over) * first) - ((v / over) * second)).SquareLength);
            }).MinBy(static row => row.Past);
            Vector2 start = _places[3 * face];
            return new Vector3(start + ((float)along * (_places[(3 * face) + 1] - start)) + ((float)beside * (_places[(3 * face) + 2] - start)), (float)(above * meters));
        };
    }

    // --- [ROWS]

    private Fin<Ground> Reading(PixelExtent extent) {
        ReadOnlyMemory<Vector2> coordinates = _body.Coordinates.Corners;
        Vector2 size = new(extent.Width, extent.Height);
        Vector2[] shares = [.. Enumerable.Range(0, coordinates.Length).Select(corner => size * new Vector2(coordinates.Span[corner].X, 1f - coordinates.Span[corner].Y))];
        float finest = Measured.Surface.Planes.Filter(static plane => plane.Property is material_property.convexity).Map(static plane => plane.Radius).Min(float.MaxValue);
        return Seq((Property: material_property.convexity, Lane: 0, Radius: finest), (Property: material_property.convexity, Lane: 1, Radius: finest),
                (Property: material_property.visibility, Lane: 0, Radius: 0f), (Property: material_property.rain, Lane: 0, Radius: 0f))
            .Traverse(row => Measured.Surface.Lane(row.Property, row.Lane, row.Radius, margin: 2).ToFin(Fault.Of(RhinoReason.Missing, row.Property))).As()
            .Map(planes => new Ground(shares, planes.Strict()));
    }

    [Description("Rain the chart would get with nothing around it, by the mean of the ways its faces look")]
    private float Open(Ground ground, int[] faces) {
        Vector3 facing = faces.Aggregate(Vector3.Zero, (held, face) => {
            (Vector2 along, Vector2 beside) = (ground.Shares[(3 * face) + 1] - ground.Shares[3 * face], ground.Shares[(3 * face) + 2] - ground.Shares[3 * face]);
            return held + (float.Abs((along.X * beside.Y) - (beside.X * along.Y)) * _facings[face]);
        });
        return facing.LengthSquared() > 0f ? _measures.OpenRain(Vector3.Normalize(facing)) : 0f;
    }

    private IO<Unit> Written(Ground ground, MeshAtlas atlas, int finer, Rectangle window, float open, ChartRows rows) {
        const int Band = 1 << 22;
        int width = finer * window.Width;
        return toSeq(Enumerable.Range(0, finer * window.Height).Chunk(int.Max(1, Band / width))).IterM(band =>
            from read in atlas.Sites(0, new mesh_window { x = (uint)(finer * window.X), y = (uint)((finer * window.Y) + band[0]), width = (uint)width, height = (uint)band.Length })
            from written in IO.lift(environment => ignore(Parallel.ForEach(band, new ParallelOptions { CancellationToken = environment.Token }, row =>
                Written(ground, read.Sites.Span.Slice((row - band[0]) * width, width), open, rows.Points().GetRowSpan(row), rows.Shape().GetRowSpan(row), rows.Supply().GetRowSpan(row)))))
            select written);
    }

    private void Written(Ground ground, ReadOnlySpan<mesh_site> sites, float open, Span<Vector4> points, Span<Vector4> shape, Span<Vector2> supply) {
        for (int column = 0; column < sites.Length; column++) {
            mesh_site site = sites[column];
            Vector2 at = On(ground.Shares, site);
            (points[column], shape[column], supply[column]) = site.coverage is 0f ? default : (
                new Vector4(On(_places.AsSpan(), site), 0f, site.coverage),
                new Vector4(Sampled(ground.Planes[0].Span, at, 0f), Sampled(ground.Planes[1].Span, at, 0f), Sampled(ground.Planes[2].Span, at, 1f), 0f),
                new Vector2(open > 0f ? Sampled(ground.Planes[3].Span, at, open) / open : 0f, 1f));
        }
    }

    private static Vector2 On(ReadOnlySpan<Vector2> corners, mesh_site site) {
        ReadOnlySpan<Vector2> face = corners.Slice(3 * (int)site.triangle, 3);
        return face[0] + (site.weights.X * (face[1] - face[0])) + (site.weights.Y * (face[2] - face[0]));
    }

    private static float Sampled(ReadOnlySpan2D<float> plane, Vector2 at, float absent) {
        (float x, float y) = (at.X - 0.5f, at.Y - 0.5f);
        (int left, int top) = ((int)float.Floor(x), (int)float.Floor(y));
        (int first, int last) = (int.Clamp(left, 0, plane.Width - 1), int.Clamp(left + 1, 0, plane.Width - 1));
        (ReadOnlySpan<float> above, ReadOnlySpan<float> below) = (plane.GetRowSpan(int.Clamp(top, 0, plane.Height - 1)), plane.GetRowSpan(int.Clamp(top + 1, 0, plane.Height - 1)));
        return float.Lerp(float.Lerp(Held(above[first]), Held(above[last]), x - left), float.Lerp(Held(below[first]), Held(below[last]), x - left), y - top);

        float Held(float value) => float.IsNaN(value) ? absent : value;
    }
}
