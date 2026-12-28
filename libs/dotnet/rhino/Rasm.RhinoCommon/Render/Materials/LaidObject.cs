using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Forming;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.Materials.Meshes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What of an object forms at once: one flat or smoothly curved piece, or every piece where the water of a storm runs on from one to the next. Each piece lies upright")]
public sealed record LaidDomain(
    [property: Description("Changes when anything that forms the window does, and never because of a piece that forms apart")] UInt128 Identity,
    [property: Description("Texels that form together, in the picture of the whole")] Rectangle Area,
    [property: Description("Those of them to keep")] Rectangle Window,
    [property: Description("""
        Writes every texel in memory it is given, row by row from the top left and as large as the area. First the point of the material in meters, x along its courses, y down and z into the wall.
        W is the share of the texel a piece covers, and below 0 where the surface goes on past its border. Then the number of the piece, its top bit set where the material lies mirrored on it.
        Answers where the surface goes on past each piece, and nothing for one that forms apart
        """)]
    Func<Func<Span2D<Vector4>>, Func<Span2D<uint>>, IO<ReadOnlyMemory<imaging_continuation>>> Write,
    [property: Description("What was measured on the object, in the texels and at the radii it was measured in, and in meters of the material. Rain is a share of what the same face takes in the open")]
    Seq<MeasuredPlane> Known) {
    [Description("What the object states for itself, its strokes as the window sees them. One round a corner lies behind it at its true distance")]
    public MaterialInstance Instance { get; init; } = new();

    [Description("Pieces a person drew on it, which take the place of the units the design lays")]
    public Option<GivenOutline> Outline { get; init; }
}

[Description("A measured object with the place of every spot of it in a material, as a finish lies on it")]
public sealed record LaidObject {
    private const int Largest = 1 << 14;
    private const int Margin = 3;

    private sealed record Part(Rectangle Area, Rectangle Window, HashMap<string, Seq<field_waypoint>> Strokes, Seq<(VectorPath Outline, Seq<string> Words)> Pieces) {
        internal bool IsBare => Strokes.IsEmpty && Pieces.IsEmpty;
    }

    private readonly MeshBody _body;
    private readonly double _meters;
    private readonly UInt128 _stated;
    private readonly UInt128 _lying;
    private readonly float _reach;
    private readonly ImmutableArray<Vector2> _places;
    private readonly ImmutableArray<bool> _mirrored;

    public MeasuredObject Measured { get; }

    [Description("The finish it was laid with, each image of its design where this machine has it")]
    public MaterialFinish Finish { get; }

    public MaterialOverrides Overrides { get; }

    [Description("Stands for the object, what surrounds it, how the finish lies on it and what a person left on it. Equal on every machine that opens the model, as it holds what the model stores and nothing computed of it")]
    public UInt128 Digest => Among(Measured.Among);

    [Description("Digests it had before edits around it that moved no measured value, whose maps are still its own")]
    public Seq<UInt128> Earlier => Measured.Earlier.Map(Among);

    [Description("Changes when a face takes another place in the maps")]
    public UInt128 Sheet { get; }

    private LaidObject(MeasuredObject measured, MaterialFinish finish, MaterialOverrides overrides, UInt128 placement, float reach, double meters, ImmutableArray<Vector2> places) {
        MeshBody body = SurfaceMeasurement.Body(measured.Mesh, Transform.Identity, meters);
        (Measured, Finish, Overrides, _reach, _meters, _body, _places) = (measured, finish, overrides, reach, meters, body, places);
        _stated = ContentKeys.Of(nameof(Overrides), hash => hash.Number(measured.Surface.Texel.Meters.ToDouble()).Number(finish.Scale).Single(reach));
        _lying = ContentKeys.Of(nameof(MaterialFinish), hash => Seq(finish.Formed.Meters.ToDouble(), finish.Scale, finish.MappedScale, finish.Across, finish.Up, finish.Rotation, meters)
            .Fold(hash.Integer(overrides.Digest).Integer(placement).Flag(finish.IsMapped), static (rows, number) => rows.Number(number)));
        ReadOnlyMemory<Vector2> sheet = body.Coordinates.Corners;
        _mirrored = [.. Enumerable.Range(0, places.Length / 3).Select(face => Turn(places.AsSpan(), face) * Turn(sheet.Span, face) > 0f)];
        Point3d middle = measured.Mesh.GetBoundingBox(accurate: false).Center;
        Sheet = ContentKeys.Of(nameof(Sheet), hash => hash.Number(middle.X).Number(middle.Y).Number(middle.Z).Bytes(MemoryMarshal.AsBytes(body.Positions.Span))
            .Bytes(MemoryMarshal.AsBytes(body.Coordinates.Values.Span)).Bytes(MemoryMarshal.AsBytes(body.Triangles.Span)));
    }

    private UInt128 Among(UInt128 surroundings) => ContentKeys.Of(nameof(LaidObject), hash => hash.Integer(_lying).Integer(surroundings));

    private static float Turn(ReadOnlySpan<Vector2> corners, int face)
        => Vector2.Cross(corners[(3 * face) + 1] - corners[3 * face], corners[(3 * face) + 2] - corners[3 * face]);

    // --- [LAYING]

    [Description("The reach is that of the measuring, in meters. A distance to something farther away counts as that far")]
    public static IO<LaidObject> Of(RhinoDoc doc, MaterialFinish finish, MeasuredObject measured, float reach)
        => from units in DocumentUnits.Read(doc)
           from design in DesignMaterial.Resolve(finish.Design, doc)
           from stated in new ObjectTarget.At(Seq(measured.Path)).Placed(doc).Bind(MaterialOverrides.Read)
           from held in IO.lift(stated.Head.ToFin(Fault.Of(RhinoReason.Missing, measured.Path)))
           let standing = held.Placed with { Placement = measured.Placement }
           from placement in (from laid in TexturePlacement.Of(standing, finish.MappingChannel) from digest in laid.Traverse(static found => found.Digest).As() select digest.IfNone(default(UInt128))).Bracket()
           let points = measured.Mesh.Vertices.ToPoint3dArray()
           let triangles = measured.Mesh.Faces.ToIntArray(asTriangles: true)
           from shares in finish.Repeats(doc, standing, toSeq(triangles).Map(corner => points[corner]).Strict())
           let repeat = finish.Formed.Meters.ToDouble()
           select new LaidObject(measured, finish with { Design = design }, held.Overrides, placement, reach, Quantities.From(1d, units.Length).Meters.ToDouble(),
               [.. shares.Map(share => new Vector2((float)(share.X * repeat), (float)((1d - share.Y) * repeat)))]);

    [Description("Maps of the finish on this object, with what stands around it. Read answers a picture of the whole object at the sizes its Extent gives")]
    public IO<FinishMaps> Maps()
        => from forming in IO.lift(static () => DesignMaterial.Forming)
           from maps in forming.Maps(this)
           select maps;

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
        => UnitsNet.Length.FromMeters(Quantities.Exact(Measured.Surface.Texel.Meters.ToDouble() * Measured.Surface.Coverage.Extent.Width / (extent.Width * Finish.Scale)));

    [Description("""
        Forms every chart by itself and lays them side by side, so one that did not change can be answered from an earlier forming. A storm joins all charts, whose water then runs from one to the next.
        A chart with strokes or a drawing of its own forms once more with all others around it, as what lies on it would show on each that takes the same part of the material
        """)]
    public IO<MaterialMaps> Formed(PixelExtent extent, Func<LaidDomain, IO<MaterialMaps>> form) {
        PixelExtent measured = Measured.Surface.Coverage.Extent;
        int finer = extent.Width / measured.Width;
        return (from whole in IO.lift(Fault.Unless(finer > 0 && (extent.Width, extent.Height) == (finer * measured.Width, finer * measured.Height), RhinoReason.Mismatched, (extent, measured)))
                from shapes in Scopes.Acquired(MeshShape.Prepared([_body]), static made => IO.lift(() => made.Iter(static shape => shape.Dispose())))
                from coarse in Scopes.Acquired(shapes[0].Atlas(new() { slot = uint.MaxValue, width = (uint)measured.Width, height = (uint)measured.Height, reach = Margin }))
                from fine in Scopes.Acquired(shapes[0].Atlas(new() { slot = uint.MaxValue, width = (uint)extent.Width, height = (uint)extent.Height, reach = (uint)(finer * Margin) }))
                from read in new MeshPlaces.Texels(coarse).Surface(MeshRows.Charts)
                from known in IO.lift(Given)
                from stated in IO.lift(() => Parts(Windows(read.Charts, measured), measured))
                from parts in stated.MapM(part =>
                    from around in IO.lift(known.Traverse(plane => plane.Values.Cut(part.Area).Map(values => plane with { Values = values.Rebased() })).As())
                    from identity in Identity(coarse, finer, part, around)
                    from maps in form(new LaidDomain(identity, Finer(part.Area), Finer(part.Window), (points, charts) => Written(fine, finer, part.Area, points, charts), around) {
                        Instance = MaterialInstance.Of(Overrides.On(new LayoutWall())) with { Strokes = part.Strokes },
                        Outline = Conversions.Present(!part.Pieces.IsEmpty, part.Pieces).Map<GivenOutline>(pieces => GivenOutline.Drawing.Of(Finish.Design, pieces, Overrides.Seed.To())),
                    })
                    select (Finer(part.Window), maps))
                from laid in IO.lift(() => MaterialMaps.Laid(extent, new MapPlacement.Unwrapped(Pitch: Some(Texel(extent))), parts))
                select laid).Bracket();

        Rectangle Finer(Rectangle area) => new(finer * area.X, finer * area.Y, finer * area.Width, finer * area.Height);
    }

    private bool Joins => Finish.Design.Steps.Exists(static step => step.Stage.Name is nameof(material_weathering));

    private Seq<Part> Parts(Seq<Rectangle> windows, PixelExtent extent) {
        Rectangle whole = new(0, 0, extent.Width, extent.Height);
        Seq<int[]> faces = windows.Map(window => Faces(window, extent)).Strict();
        Seq<Part> charts = windows.Zip(faces).Zip(Drawn(faces), (piece, pieces) => new Part(Joins ? whole : piece.First, piece.First, Stroked(piece.Second), pieces)).Strict();
        return Joins ? new Part(whole, whole, [], []).Cons(charts.Filter(static part => !part.IsBare)).Strict() : charts;
    }

    private IO<UInt128> Identity(MeshAtlas atlas, int finer, Part part, Seq<MeasuredPlane> known)
        => from points in IO.lift(() => new Vector4[part.Area.Width * part.Area.Height])
           from charts in IO.lift(() => new uint[points.Length])
           from onward in Written(atlas, 1, part.Area, () => new Span2D<Vector4>(points, part.Area.Height, part.Area.Width), () => new Span2D<uint>(charts, part.Area.Height, part.Area.Width))
           select ContentKeys.Of(nameof(LaidDomain), hash => hash.Integer(_stated).Integer((part.IsBare ? Overrides with { Strokes = [], Drawings = [] } : Overrides).Digest)
               .Bytes(MemoryMarshal.AsBytes<int>([
                   finer, part.Area.Width, part.Area.Height, part.Window.X - part.Area.X, part.Window.Y - part.Area.Y, part.Window.Width, part.Window.Height,
               ])).Bytes(MemoryMarshal.AsBytes(points.AsSpan())).Bytes(MemoryMarshal.AsBytes(onward.Span))
               .Rows(known, static (rows, plane) => rows.Integer((int)plane.Property).Single(plane.Radius).Integer(plane.Values.Digest)));

    private static Seq<Rectangle> Windows(ReadOnlyMemory<uint> charts, PixelExtent extent)
        => toSeq(Enumerable.Range(0, charts.Length).Where(index => charts.Span[index] > 0u)
            .AggregateBy(index => charts.Span[index], static _ => Rectangle.Empty, (held, index) => {
                Rectangle texel = new(index % extent.Width, index / extent.Width, 1, 1);
                return held.IsEmpty ? texel : Rectangle.Union(held, texel);
            }).Select(row => Rectangle.Intersect(Rectangle.Inflate(row.Value, Margin, Margin), new Rectangle(0, 0, extent.Width, extent.Height)))).Strict();

    private int[] Faces(Rectangle window, PixelExtent extent) {
        ReadOnlyMemory<Vector2> corners = _body.Coordinates.Corners;
        return [.. Enumerable.Range(0, corners.Length / 3).Where(face => {
            Vector2 middle = (corners.Span[3 * face] + corners.Span[(3 * face) + 1] + corners.Span[(3 * face) + 2]) / 3f;
            return window.Contains((int)(extent.Width * middle.X), (int)(extent.Height * (1f - middle.Y)));
        })];
    }

    // --- [STROKES]

    [Description("Strokes as these faces see them. A field whose strokes all lie on sides that look another way has none here, and one that shows keeps them all, as each is known by its number")]
    private HashMap<string, Seq<field_waypoint>> Stroked(int[] faces)
        => Overrides.Strokes.IsEmpty ? [] : Overrides.Painted(Placing(faces)).Filter(static points =>
            points.Exists(static point => point.facing == Vector3.Zero || point.facing.Z < -1f / 1024f));

    [Description("Takes a point of the model to the material by the nearest triangle of a chart, as if that triangle went on without end. Z runs into the wall, so the way out is below 0")]
    private Func<Point3d, Vector3> Placing(int[] faces) {
        Transform back = Measured.Placement.TryGetInverse(out Transform inverse) ? inverse : Transform.Identity;
        Point3d[] points = Measured.Mesh.Vertices.ToPoint3dArray();
        int[] corners = Measured.Mesh.Faces.ToIntArray(asTriangles: true);
        double meters = _meters / Finish.Scale;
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
            return new Vector3(start + ((float)along * (_places[(3 * face) + 1] - start)) + ((float)beside * (_places[(3 * face) + 2] - start)), (float)(-above * meters));
        };
    }

    // --- [DRAWINGS]

    [Description("Pieces each chart takes from the drawings. A drawing lies on the chart nearest to its plane, and on every other one flush with it")]
    private Seq<Seq<(VectorPath Outline, Seq<string> Words)>> Drawn(Seq<int[]> charts) {
        const double Flush = 1e-4;
        Seq<Func<Point3d, Vector3>> places = charts.Map(Placing);
        return Overrides.Drawings.Fold(charts.Map(static _ => Seq<(VectorPath Outline, Seq<string> Words)>()).Strict(), (held, drawing) => {
            Seq<(Complex X, Complex Y, Complex Origin, double Away)> laid = places.Map(place => Under(drawing, place)).Strict();
            double nearest = laid.Map(static row => row.Away).Min(double.MaxValue);
            return held.Zip(laid, (pieces, row) => row.Away > nearest + Flush ? pieces
                : pieces + drawing.Value.Pieces.Map(piece => (piece.Outline.Transformed(row.X, row.Y, row.Origin), piece.Words)).Strict()).Strict();
        });
    }

    [Description("Where the axes of a drawing lie in the material with y up, and how far it stands off the chart at most")]
    private static (Complex X, Complex Y, Complex Origin, double Away) Under(Placed<PieceDrawing> drawing, Func<Point3d, Vector3> place) {
        return new VectorPath(drawing.Value.Pieces.Bind(static piece => piece.Outline.Subpaths).Strict()).Bounds.Map(box => {
            (Complex middle, double reach) = (new Complex(box.Center.X, box.Center.Y), double.Max(box.HalfSize.X, box.HalfSize.Y));
            (Vector3 center, Vector3 across, Vector3 up) = (At(middle), At(middle + reach), At(middle + (Complex.ImaginaryOne * reach)));
            (Complex x, Complex y) = ((Upright(across) - Upright(center)) / reach, (Upright(up) - Upright(center)) / reach);
            return (x, y, Upright(center) - (middle.Real * x) - (middle.Imaginary * y), (double)float.Max(float.Abs(center.Z), float.Max(float.Abs(across.Z), float.Abs(up.Z))));
        }).IfNone((Complex.One, Complex.ImaginaryOne, Complex.Zero, double.MaxValue));

        Vector3 At(Complex at) => place(drawing.Origin + (at.Real * drawing.X) + (at.Imaginary * drawing.Y));

        static Complex Upright(Vector3 at) => new(at.X, -at.Y);
    }

    // --- [ROWS]

    private Fin<Seq<MeasuredPlane>> Given()
        => SurfaceMeasures.Reads(Finish.Design).Traverse(property => Fault.Unless(Measured.Surface.Planes.Exists(plane => plane.Property == property), RhinoReason.Missing, property).Map(_ => property)).As()
            .Map(read => (Measured.Surface with { Planes = Measured.Surface.Planes.Filter(plane => read.Exists(property => property == plane.Property)).Strict() }).Given(Finish.Scale, _reach));

    private IO<ReadOnlyMemory<imaging_continuation>> Written(MeshAtlas atlas, int finer, Rectangle area, Func<Span2D<Vector4>> points, Func<Span2D<uint>> charts) {
        const int Band = 1 << 22;
        int width = finer * area.Width;
        return toSeq(Enumerable.Range(0, finer * area.Height).Chunk(int.Max(1, Band / width))).Map(band => (Rows: band, Window: new mesh_window {
            x = (uint)(finer * area.X), y = (uint)((finer * area.Y) + band[0]), width = (uint)width, height = (uint)band.Length,
        })).MapM(band =>
            from read in new MeshPlaces.Texels(atlas) { Window = band.Window }.Surface(MeshRows.Sites | MeshRows.Charts)
            from written in IO.lift(environment => ignore(Parallel.ForEach(band.Rows, new ParallelOptions { CancellationToken = environment.Token }, row => {
                int first = (row - band.Rows[0]) * width;
                Written(read.Sites.Span.Slice(first, width), read.Charts.Span.Slice(first, width), points().GetRowSpan(row), charts().GetRowSpan(row));
            })))
            from onward in Joins ? atlas.Continuations(band.Window).Map(static found => MemoryMarshal.Cast<mesh_continuation, imaging_continuation>(found.Continuations.Span).ToArray()) : IO.pure<imaging_continuation[]>([])
            select onward).Map(static bands => (ReadOnlyMemory<imaging_continuation>)bands.AsEnumerable().SelectMany(static rows => rows).ToArray());
    }

    private void Written(ReadOnlySpan<mesh_site> sites, ReadOnlySpan<uint> charts, Span<Vector4> points, Span<uint> numbers) {
        const uint Mirrored = 1u << 31;
        for (int column = 0; column < sites.Length; column++) {
            mesh_site site = sites[column];
            (points[column], numbers[column]) = site.coverage is 0f ? default
                : (new Vector4(On(_places.AsSpan(), site), 0f, site.coverage), _mirrored[(int)site.triangle] ? charts[column] | Mirrored : charts[column] & ~Mirrored);
        }
    }

    private static Vector2 On(ReadOnlySpan<Vector2> corners, mesh_site site) {
        ReadOnlySpan<Vector2> face = corners.Slice(3 * (int)site.triangle, 3);
        return face[0] + (site.weights.X * (face[1] - face[0])) + (site.weights.Y * (face[2] - face[0]));
    }
}
