using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using BitFaster.Caching.Lru;
using CommunityToolkit.HighPerformance;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Forming;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.Materials.Meshes;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A measured object with the place of every spot of it in a material, as a finish lies on it")]
internal sealed record LaidObject {
    private const int Largest = 1 << 14;
    private const int Margin = 3;

    [Description("What forms at once: one flat or smoothly curved piece, or every piece where the water of a storm runs on from one to the next. Of the texels that form together the window is kept")]
    private sealed record Part(Rectangle Area, Rectangle Window, HashMap<string, Seq<field_waypoint>> Strokes, Seq<(VectorPath Outline, Seq<string> Words)> Pieces, Seq<LayoutZone> Zones) {
        internal bool IsBare => Strokes.IsEmpty && Pieces.IsEmpty && Zones.IsEmpty;
    }

    private sealed record Chart(UInt128 File, Part Part, MaterialOverrides Overrides);

    private static readonly ConcurrentLru<UInt128, Chart> s_charts = new(capacity: 512);

    private readonly MeshBody _body;
    private readonly double _meters;
    private readonly UInt128 _stated;
    private readonly UInt128 _lying;
    private readonly float _reach;
    private readonly ImmutableArray<Vector2> _places;
    private readonly ImmutableArray<bool> _mirrored;

    internal MeasuredObject Measured { get; }

    [Description("The finish it was laid with, each image of its design where this machine has it")]
    internal MaterialFinish Finish { get; }

    private MaterialOverrides Overrides { get; }
    private WallSetting Setting { get; }

    [Description("Changes when a face takes another place in the maps")]
    internal UInt128 Sheet { get; }

    private LaidObject(MeasuredObject measured, MaterialFinish finish, MaterialOverrides overrides, WallSetting setting, UInt128 placement, float reach, double meters, ImmutableArray<Vector2> places) {
        MeshBody body = SurfaceMeasurement.Body(measured.Mesh, Transform.Identity, meters);
        (Measured, Finish, Overrides, Setting, _reach, _meters, _body, _places) = (measured, finish, overrides, setting, reach, meters, body, places);
        _stated = ContentKeys.Of("Overrides", hash => hash.Number(measured.Surface.Texel.Meters.ToDouble()).Number(finish.Scale).Single(reach));
        _lying = ContentKeys.Of("MaterialFinish", hash => Seq(finish.Formed.Meters.ToDouble(), finish.Scale, finish.MappedScale, finish.Across, finish.Up, finish.Rotation, meters)
            .Fold(hash.Integer(overrides.Digest).Integer(placement).Flag(finish.IsMapped)
                .Rows(setting.Zones, Hashed).Optional(setting.Stone, static (rows, stone) => Framed(Hashed(rows, stone.Side), stone.Face.Origin, stone.Face.XAxis, stone.Face.YAxis).Number(stone.Width)),
                static (rows, number) => rows.Number(number)));
        ReadOnlyMemory<Vector2> sheet = body.Coordinates.Corners;
        _mirrored = [.. Enumerable.Range(0, places.Length / 3).Select(face => Turn(places.AsSpan(), face) * Turn(sheet.Span, face) > 0f)];
        Point3d middle = measured.Mesh.GetBoundingBox(accurate: false).Center;
        Sheet = ContentKeys.Of("Sheet", hash => hash.Number(middle.X).Number(middle.Y).Number(middle.Z).Bytes(MemoryMarshal.AsBytes(body.Positions.Span))
            .Bytes(MemoryMarshal.AsBytes(body.Coordinates.Values.Span)).Bytes(MemoryMarshal.AsBytes(body.Triangles.Span)));

        static XxHash128 Hashed(XxHash128 rows, Placed<LayoutZone> zone) => Framed(rows.Integer(zone.Value.Digest), zone.Origin, zone.X, zone.Y);

        static XxHash128 Framed(XxHash128 rows, Point3d origin, Vector3d x, Vector3d y)
            => Seq(origin.X, origin.Y, origin.Z, x.X, x.Y, x.Z, y.X, y.Y, y.Z).Fold(rows, static (sum, number) => sum.Number(number));
    }

    private static float Turn(ReadOnlySpan<Vector2> corners, int face)
        => Vector2.Cross(corners[(3 * face) + 1] - corners[3 * face], corners[(3 * face) + 2] - corners[3 * face]);

    // --- [LAYING]

    [Description("The reach is that of the measuring. A distance to something farther away counts as that far")]
    internal static IO<LaidObject> Of(RhinoDoc doc, MaterialFinish finish, MeasuredObject measured, UnitsNet.Length reach, Option<WallSetting> stated = default, Guid material = default)
        => from units in DocumentUnits.Read(doc)
           from current in measured.Current(doc)
           from rows in MaterialOverrides.Read([current])
           from held in IO.lift(rows.Head.ToFin(Fault.Of(RhinoReason.Missing, measured.Path)))
           let standing = held.Placed with { Placement = measured.Placement }
           let setting = stated.IfNone(static () => new WallSetting())
           from wall in setting.Wall.Traverse(static found => MaterialOverrides.Read([found]).Map(static read => read.Head)).As()
           let overrides = wall.Bind(identity).Map(row => held.Overrides.Within(row.Overrides, measured.Mesh.GetBoundingBox(measured.Placement))).IfNone(held.Overrides)
           from worn in IO.lift(() => overrides.In(material, finish.Design))
           from design in DesignMaterial.Resolve(worn, doc)
           from placement in (from laid in TexturePlacement.Of(standing, finish.MappingChannel) from digest in laid.Traverse(static found => found.Digest).As() select digest.IfNone(default(UInt128))).Bracket()
           let points = measured.Mesh.Vertices.ToPoint3dArray()
           let triangles = measured.Mesh.Faces.ToIntArray(asTriangles: true)
           from shares in finish.Repeats(doc, standing, toSeq(triangles).Map(corner => points[corner]).Strict())
           let repeat = finish.Formed.Meters.ToDouble()
           select new LaidObject(measured, finish with { Design = design }, overrides, setting, placement, (float)reach.Meters, Quantities.From(1d, units.Length).Meters.ToDouble(),
               [.. shares.Map(share => new Vector2((float)(share.X * repeat), (float)((1d - share.Y) * repeat)))]);

    // --- [CHARTS]

    [Description("Largest picture with no side longer than this, at the size it was measured or larger. A texel keeps it from getting finer than that width on the object")]
    internal Fin<PixelExtent> Extent(int side, Option<UnitsNet.Length> texel = default) => Sized(Measured.Surface.Coverage.Extent, Measured.Surface.Texel, side, texel);

    internal static Fin<PixelExtent> Sized(PixelExtent measured, UnitsNet.Length width, int side, Option<UnitsNet.Length> texel) {
        int finest = int.Max(1, int.Min(side, Largest) / int.Max(measured.Width, measured.Height));
        int finer = texel.Map(asked => int.Clamp(int.CreateSaturating(double.Ceiling((width.Meters / asked.Meters).ToDouble() - 1e-6d)), 1, finest)).IfNone(finest);
        return PixelExtent.Validated(finer * measured.Width, finer * measured.Height);
    }

    [Description("Width of one texel in the material, for a picture of this size")]
    private UnitsNet.Length Texel(PixelExtent extent)
        => UnitsNet.Length.FromMeters(Quantities.Exact(Measured.Surface.Texel.Meters.ToDouble() * Measured.Surface.Coverage.Extent.Width / (extent.Width * Finish.Scale)));

    [Description("""
        Maps of the finish on this object among what stands around it, at the sizes Extent gives. The number stands for the design, how it lies, what a person left on the object and what surrounds it.
        It is equal on every machine that opens the model, as it holds what the model stores and nothing computed of it
        """)]
    internal IO<FinishMaps> Source {
        get {
            return Finish.Design.Identity.Map(design => new FinishMaps(Among(design, Measured.Among), (extent, properties) => Formed(design, extent, properties)) {
                Earlier = Measured.Earlier.Map(surroundings => Among(design, surroundings)).Strict(),
            });

            UInt128 Among(UInt128 design, UInt128 surroundings)
                => ContentKeys.Of("LaidObject", hash => hash.Integer(design).Integer(ContentKeys.Of("LaidObject", laid => laid.Integer(_lying).Integer(surroundings))));
        }
    }

    [Description("""
        Forms every chart by itself and lays them side by side, so one that did not change is read back from an earlier forming on this machine. A storm joins all charts, whose water then runs from one to the next.
        A chart with strokes or a drawing of its own forms once more with all others around it, as what lies on it would show on each that takes the same part of the material
        """)]
    private IO<MaterialMaps> Formed(UInt128 design, PixelExtent extent, Seq<MaterialProperty> properties) {
        PixelExtent measured = Measured.Surface.Coverage.Extent;
        int finer = extent.Width / measured.Width;
        return (from whole in IO.lift(Fault.Unless(finer > 0 && (extent.Width, extent.Height) == (finer * measured.Width, finer * measured.Height), RhinoReason.Mismatched, (extent, measured)))
                from forming in IO.lift(static () => DesignMaterial.Forming)
                from library in forming.Library(Finish.Design)
                from files in IO.lift(static () => MaterialBake.Files)
                from program in use(library.Compile(Finish.Design))
                from shapes in Scopes.Acquired(MeshShape.Prepared([_body]), static made => IO.lift(() => made.Iter(static shape => shape.Dispose())))
                from coarse in Scopes.Acquired(shapes[0].Atlas(new Size(measured.Width, measured.Height), Margin))
                from fine in Scopes.Acquired(shapes[0].Atlas(new Size(extent.Width, extent.Height), finer * Margin))
                from read in new MeshPlaces.Texels(coarse).Surface(MeshRows.Charts)
                from known in IO.lift(Given)
                from stated in IO.lift(() => Parts(Windows(read.Charts, measured), measured))
                from parts in stated.MapM(part =>
                    from around in IO.lift(known.Traverse(plane => plane.Values.Cut(part.Area).Map(values => plane with { Values = values.Rebased() })).As())
                    from piece in Identity(coarse, finer, part, around)
                    let source = ContentKeys.Of("LaidDomain", hash => hash.Integer(design).Integer(library.Digest).Integer(piece.Key).Rows(properties, static (rows, property) => rows.Integer((int)property)))
                    from maps in Cached(files, source, program, fine, finer, Texel(extent), part, piece.Points, around, properties)
                    select (Finer(part.Window), maps))
                from laid in IO.lift(() => MaterialMaps.Laid(extent, new MapPlacement.Unwrapped(Pitch: Some(Texel(extent))), parts))
                select laid).Bracket();

        Rectangle Finer(Rectangle area) => new(finer * area.X, finer * area.Y, finer * area.Width, finer * area.Height);
    }

    [Description("A bake of the whole object without what a person left on it, no larger than the side unless it was measured finer. It lasts as long as the scope that asks")]
    internal IO<MaterialRaster> Raster(int side)
        => from extent in IO.lift(Extent(side))
           let measured = Measured.Surface.Coverage.Extent
           let finer = extent.Width / measured.Width
           let whole = new Rectangle(0, 0, measured.Width, measured.Height)
           from forming in IO.lift(static () => DesignMaterial.Forming)
           from library in forming.Library(Finish.Design)
           from program in use(library.Compile(Finish.Design))
           from shapes in Scopes.Acquired(MeshShape.Prepared([_body]), static made => IO.lift(() => made.Iter(static shape => shape.Dispose())))
           from atlas in Scopes.Acquired(shapes[0].Atlas(new Size(extent.Width, extent.Height), finer * Margin))
           from known in IO.lift(Given)
           from raster in Raster(program, atlas, finer, new Part(whole, whole, [], [], []), known, Texel(extent))
           select raster;

    [Description("A bake of one part, which lasts as long as the scope that asks")]
    private IO<MaterialRaster> Raster(MaterialProgram program, MeshAtlas atlas, int finer, Part part, Seq<MeasuredPlane> known, UnitsNet.Length pitch)
        => from extent in IO.lift(PixelExtent.Validated(finer * part.Area.Width, finer * part.Area.Height))
           from points in use(program.Library.Texture(extent))
           from charts in use(program.Library.Texture(extent, lanes: 1, TextureScalar.Uint32))
           from onward in Written(atlas, finer, part.Area, points.Texels<Vector4>, charts.Texels<uint>)
           from supplies in known.MapM(plane => use(program.Library.Texture(plane.Values)).Map(texture => new MaterialSupply(texture, plane)))
           from raster in use(program.Raster(new MaterialDomain.Object(new MaterialAtlas(points, pitch) { Charts = Some(charts), Continuations = onward }) {
               Instance = Overrides.On(new LayoutWall { Zones = part.Zones }) with { Strokes = part.Strokes },
               Surroundings = new() {
                   Supplies = supplies,
                   Outline = Conversions.Present(!part.Pieces.IsEmpty, part.Pieces).Map<GivenOutline>(pieces => GivenOutline.Drawing.Of(Finish.Design, pieces, Overrides.Seed.To())),
               },
           }))
           select raster;

    // --- [CHANGES]

    private IO<MaterialMaps> Cached(MaterialCache files, UInt128 source, MaterialProgram program, MeshAtlas atlas, int finer, UnitsNet.Length pitch,
        Part part, Vector4[] points, Seq<MeasuredPlane> known, Seq<MaterialProperty> properties) {
        UInt128 slot = ContentKeys.Of("Chart", hash => hash.Id(Measured.Identity).Integer(source).Integer(part.Window.X).Integer(part.Window.Y));
        MaterialOverrides stated = Overrides with { Strokes = part.Strokes.IsEmpty ? [] : Overrides.Strokes, Drawings = part.Pieces.IsEmpty ? [] : Overrides.Drawings };
        Chart next = new(ContentKeys.Of("LaidDomain", hash => hash.Integer(source).Integer(stated.Digest)), part, stated);
        Rectangle window = new(finer * (part.Window.X - part.Area.X), finer * (part.Window.Y - part.Area.Y), finer * part.Window.Width, finer * part.Window.Height);
        return from maps in files.Maps(next.File, stream => (
                   from raster in Raster(program, atlas, finer, part, known, pitch)
                   from prior in IO.lift(() => !Joins && s_charts.TryGet(slot, out Chart? earlier) && earlier.File != next.File ? Some(earlier) : None)
                   from held in prior.Traverse(chart => files.Find(chart.File)).As()
                   from changed in (from chart in prior from saved in held.Bind(identity) select (chart, saved)).Traverse(pair => Changed(pair.chart, next, program, points, finer, pitch)
                       .Bind(area => area.IsEmpty ? IO.pure(pair.saved) : raster.Maps(properties, Some(area)).Bind(patch => IO.lift(() => pair.saved.With(patch))))).As()
                       | @catch(static error => error.IsExpected && !error.IsCancellation, static _ => IO.pure(Option<MaterialMaps>.None))
                   from written in changed.Match(
                       Some: maps => files.Format.Write(stream, maps.Placement, maps.Values, maps.Properties.Map(property => (property, maps.Stream(property), Some(maps.Range(property)))).Strict()),
                       None: () => raster.Archive(stream, properties, files.Format, window: window))
                   select written).Bracket())
               from kept in IO.lift(() => { s_charts.AddOrUpdate(slot, next); })
               select maps;
    }

    [Description("Bounds of the old and new marks in material space, projected back through every texel of this chart. Convexity, sky and the atlas margin widen the window")]
    private IO<Rectangle> Changed(Chart before, Chart after, MaterialProgram program, Vector4[] points, int finer, UnitsNet.Length pitch) {
        int width = after.Part.Area.Width;
        double reach = double.Max(program.Radii.Map(static radius => radius.Meters.ToDouble()).Max(0d), program.Width.Meters.ToDouble() / 16d) + (Margin * finer * pitch.Meters.ToDouble());
        return from bricks in before.Overrides.Units == after.Overrides.Units && before.Overrides.Lots == after.Overrides.Lots
                   ? IO.pure(Seq<BoundingBox>()) : Units()
               let area = (bricks + Marks(before, after) + Marks(after, before)).Fold(BoundingBox.Empty, static (box, mark) => BoundingBox.Union(box, mark))
               select Window(area);

        IO<Seq<BoundingBox>> Units() {
            BoundingBox wall = new(points.Where(static point => point.W is not 0f).Select(static point => new Point3d(point.X, -point.Y, 0d)));
            LayoutWall face = new() { Zones = after.Part.Zones, Outlines = [ArcPolygon.Rectangle(wall.Min.X, wall.Min.Y, wall.Max.X, wall.Max.Y)] };
            return from old in MaterialPieces.Of(Finish.Design, new LayoutRequest { Instance = before.Overrides.On(face) })
                   from current in MaterialPieces.Of(Finish.Design, new LayoutRequest { Instance = after.Overrides.On(face) }, old)
                   let changes = toSeq(before.Overrides.Units.AsEnumerable().Except(after.Overrides.Units).Concat(after.Overrides.Units.AsEnumerable().Except(before.Overrides.Units))).Map(static unit => unit.Place).ToFrozenSet()
                   let affected = Different(old, current, changes) + Different(current, old, changes)
                   from located in IO.lift(Fault.Unless(!affected.IsEmpty, RhinoReason.Missing, nameof(LayoutPlace)))
                   select affected;

            static Seq<BoundingBox> Different(MaterialPieces source, MaterialPieces other, FrozenSet<LayoutPlace> changes) {
                FrozenSet<(LayoutPlace, int, uint, Option<LayoutEntry>)> kept = other.Pieces.Map(static piece => (piece.Place, piece.Part, piece.Element, piece.Lot)).ToFrozenSet();
                return source.Pieces.Filter(piece => changes.Contains(piece.Place) || !kept.Contains((piece.Place, piece.Part, piece.Element, piece.Lot)))
                    .Map(static piece => Box(piece.Outline.Bounds)).Strict();
            }
        }

        static Seq<BoundingBox> Marks(Chart source, Chart other)
            => source.Part.Pieces.Map((piece, index) => (piece, index)).Filter(row => !other.Part.Pieces.At(row.index).Exists(held => held.Words == row.piece.Words
                    && string.Equals(held.Outline.To(), row.piece.Outline.To(), StringComparison.Ordinal))).Choose(static row => row.piece.Outline.Bounds.Map(Box))
                + toSeq(source.Part.Strokes.AsIterable()).Bind(row => {
                    Seq<field_waypoint> prior = other.Part.Strokes.Find(row.Key).IfNone([]);
                    return row.Value.Map((point, index) => (point, index)).Filter(at => !prior.At(at.index).Exists(held => held.Equals(at.point)))
                        .Bind(at => row.Value.Skip(int.Max(0, at.index - 2)).Take(5)).Map(static point => new BoundingBox(
                            new Point3d(point.position.X - point.width, point.position.Y - point.width, 0d),
                            new Point3d(point.position.X + point.width, point.position.Y + point.width, 0d)));
                });

        static BoundingBox Box(Bounds bounds) => new(new Point3d(bounds.Min.X, -bounds.Max.Y, 0d), new Point3d(bounds.Max.X, -bounds.Min.Y, 0d));

        Rectangle Window(BoundingBox area) {
            area.Inflate(reach);
            return Enumerable.Range(0, points.Length).Where(index => points[index].W is not 0f && area.Contains(new Point3d(points[index].X, points[index].Y, 0d)))
                .Aggregate(Rectangle.Empty, (held, index) => {
                    Rectangle block = new(finer * (index % width), finer * (index / width), finer, finer);
                    return held.IsEmpty ? block : Rectangle.Union(held, block);
                });
        }
    }

    private bool Joins => Finish.Design.Steps.Exists(static step => step.Record<material_weathering>().IsSome);

    private Fin<Seq<Part>> Parts(Seq<Rectangle> windows, PixelExtent extent) {
        Rectangle whole = new(0, 0, extent.Width, extent.Height);
        Seq<int[]> faces = windows.Map(window => Faces(window, extent)).Strict();
        return faces.Traverse(Zoned).As().Map(zones => windows.Zip(faces).Zip(Drawn(faces).Zip(zones),
                (piece, laid) => new Part(Joins ? whole : piece.First, piece.First, Stroked(piece.Second), laid.First, laid.Second)).Strict())
            .Map(charts => Joins ? new Part(whole, whole, [], [], []).Cons(charts.Filter(static part => !part.IsBare)).Strict() : charts);
    }

    private IO<(UInt128 Key, Vector4[] Points)> Identity(MeshAtlas atlas, int finer, Part part, Seq<MeasuredPlane> known)
        => from points in IO.lift(() => new Vector4[part.Area.Width * part.Area.Height])
           from charts in IO.lift(() => new uint[points.Length])
           from onward in Written(atlas, 1, part.Area, () => new Span2D<Vector4>(points, part.Area.Height, part.Area.Width), () => new Span2D<uint>(charts, part.Area.Height, part.Area.Width))
           select (ContentKeys.Of("LaidDomain", hash => hash.Integer(_stated).Integer(Overrides.Seed.To()).Rows(part.Zones, static (rows, zone) => rows.Integer(zone.Digest))
               .Bytes(MemoryMarshal.AsBytes<int>([
                   finer, part.Area.Width, part.Area.Height, part.Window.X - part.Area.X, part.Window.Y - part.Area.Y, part.Window.Width, part.Window.Height,
               ])).Bytes(MemoryMarshal.AsBytes(points.AsSpan())).Bytes(MemoryMarshal.AsBytes(onward.Span))
               .Rows(known, static (rows, plane) => rows.Integer((int)plane.Property).Single(plane.Radius).Integer(plane.Values.Digest))), points);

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
    internal HashMap<string, Seq<field_waypoint>> Stroked(int[] faces)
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
            Seq<Complex> corners = new VectorPath(drawing.Value.Pieces.Bind(static piece => piece.Outline.Subpaths).Strict()).Bounds
                .Map(static box => Seq(new Complex(box.Min.X, box.Min.Y), new Complex(box.Max.X, box.Max.Y))).IfNone([]);
            Seq<(Complex X, Complex Y, Complex Origin, double Away)> laid = places.Map(place => Under(drawing, corners, place)).Strict();
            double nearest = laid.Map(static row => row.Away).Min(double.MaxValue);
            return held.Zip(laid, (pieces, row) => row.Away > nearest + Flush ? pieces
                : pieces + drawing.Value.Pieces.Map(piece => (piece.Outline.Transformed(row.X, row.Y, row.Origin), piece.Words)).Strict()).Strict();
        });
    }

    [Description("Where the axes of a drawing lie in the material with y up, and how far it stands off the chart at most between its corners")]
    private static (Complex X, Complex Y, Complex Origin, double Away) Under<T>(Placed<T> drawing, Seq<Complex> corners, Func<Point3d, Vector3> place) {
        return corners.IsEmpty ? (Complex.One, Complex.ImaginaryOne, Complex.Zero, double.MaxValue) : Laid(
            new Complex(corners.Map(static at => at.Real).Min(double.MaxValue), corners.Map(static at => at.Imaginary).Min(double.MaxValue)),
            new Complex(corners.Map(static at => at.Real).Max(double.MinValue), corners.Map(static at => at.Imaginary).Max(double.MinValue)));

        (Complex X, Complex Y, Complex Origin, double Away) Laid(Complex low, Complex high) {
            (Complex middle, double reach) = ((low + high) / 2d, double.Max(high.Real - low.Real, high.Imaginary - low.Imaginary) / 2d);
            (Vector3 center, Vector3 across, Vector3 up) = (At(middle), At(middle + reach), At(middle + (Complex.ImaginaryOne * reach)));
            (Complex x, Complex y) = ((Upright(across) - Upright(center)) / reach, (Upright(up) - Upright(center)) / reach);
            return (x, y, Upright(center) - (middle.Real * x) - (middle.Imaginary * y), (double)float.Max(float.Abs(center.Z), float.Max(float.Abs(across.Z), float.Abs(up.Z))));
        }

        Vector3 At(Complex at) => place(drawing.Origin + (at.Real * drawing.X) + (at.Imaginary * drawing.Y));

        static Complex Upright(Vector3 at) => new(at.X, -at.Y);
    }

    // --- [ZONES]

    [Description("Openings and rings a chart takes, in the meters of the material. A wall has them where a chart lies flush with the plane of one, and a stone set into it on every side, so that each shows its brick")]
    private Fin<Seq<LayoutZone>> Zoned(int[] faces) {
        const double Flush = 1e-3;
        return Setting.Zones.IsEmpty ? Seq<LayoutZone>() : Setting.Stone.Match(
            Some: stone => {
                (bool faced, Transform round) = Round(stone, faces);
                return Laid(faced ? Setting.Zones : [stone.Side], round, double.PositiveInfinity);
            },
            None: () => Laid(Setting.Zones, Transform.Identity, Flush));

        Fin<Seq<LayoutZone>> Laid(Seq<Placed<LayoutZone>> zones, Transform round, double away) {
            Func<Point3d, Vector3> place = Placing(faces);
            return zones.Map(zone => zone with { Origin = round * zone.Origin, X = round * zone.X, Y = round * zone.Y, Z = round * zone.Z })
                .Map(zone => (zone.Value, Under: Under(zone, zone.Value.Soffit.Vertices.Map(static corner => corner.Position).Strict(), place)))
                .Filter(row => row.Under.Away <= away)
                .Traverse(static row => row.Value.Placed(row.Under.Origin, row.Under.X, row.Under.Y)).As().Map(static laid => laid.Strict());
        }
    }

    [Description("Turns the face of a stone onto the side a chart is, its longer side along that of the chart it can follow, and into the wall otherwise. Where the side is broader than the brick, the brick grows with it. Says too whether the side is the face itself or the one behind it")]
    private (bool Faced, Transform Round) Round(WallStone stone, int[] faces) {
        const double Same = 0.999d;
        Point3d[] points = [.. Measured.Mesh.Vertices.ToPoint3dArray().Select(point => Measured.Placement * point)];
        int[] corners = Measured.Mesh.Faces.ToIntArray(asTriangles: true);
        Seq<(Point3d A, Point3d B, Point3d C)> parts = toSeq(faces).Map(face => (A: points[corners[3 * face]], B: points[corners[(3 * face) + 1]], C: points[corners[(3 * face) + 2]])).Strict();
        Seq<Vector3d> normals = parts.Map(static part => Vector3d.CrossProduct(part.B - part.A, part.C - part.A)).Strict();
        Vector3d normal = normals.Fold(Vector3d.Zero, static (sum, part) => sum + part);
        Point3d middle = Point3d.Origin + parts.Zip(normals).Fold(Vector3d.Zero, static (sum, part) => sum + (part.Second.Length / 3d * (Vector3d)(part.First.A + part.First.B + part.First.C))) / normals.Sum(static part => part.Length);
        _ = normal.Unitize();
        (double toward, Plane face) = (stone.Face.ZAxis * normal, new Plane(stone.Face.Origin, stone.Face.XAxis, Vector3d.CrossProduct(-stone.Face.ZAxis, stone.Face.XAxis)));
        Vector3d along = double.Abs(stone.Face.XAxis * normal) < double.Sqrt(0.5d) ? stone.Face.XAxis : stone.Face.ZAxis;
        Plane side = new(middle, along - (along * normal * normal), Vector3d.CrossProduct(normal, along));
        double broad = 2d * parts.Bind(static part => Seq(part.A, part.B, part.C)).Map(point => double.Abs((point - middle) * side.YAxis)).Max(0d);
        return (double.Abs(toward) > Same, toward < -Same ? Transform.Identity
            : Transform.PlaneToPlane(face, side) * (toward > Same ? Transform.Identity : Transform.Scale(face.Origin, double.Max(1d, broad / stone.Width))));
    }

    // --- [ROWS]

    private Fin<Seq<MeasuredPlane>> Given()
        => SurfaceMeasures.Reads(Finish.Design).Traverse(property => Fault.Unless(Measured.Surface.Planes.Exists(plane => plane.Property == property), RhinoReason.Missing, property).Map(_ => property)).As()
            .Map(read => (Measured.Surface with { Planes = Measured.Surface.Planes.Filter(plane => read.Exists(property => property == plane.Property)).Strict() }).Given(Finish.Scale, _reach));

    [Description("""
        Writes every texel of the textures, row by row from the top left. First the point of the material in meters, x along its courses, y down and z into the wall.
        W is the share of the texel a piece covers, and below 0 where the surface goes on past its border. Then the number of the piece, its top bit set where the material lies mirrored on it.
        Answers where the surface goes on past each piece, and nothing for one that forms apart
        """)]
    private IO<ReadOnlyMemory<imaging_continuation>> Written(MeshAtlas atlas, int finer, Rectangle area, Func<Span2D<Vector4>> points, Func<Span2D<uint>> charts) {
        const int Band = 1 << 22;
        int width = finer * area.Width;
        return toSeq(Enumerable.Range(0, finer * area.Height).Chunk(int.Max(1, Band / width))).Map(band => (Rows: band, Window: new Rectangle(finer * area.X, (finer * area.Y) + band[0], width, band.Length))).MapM(band =>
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

[Description("Objects that share one picture, each with its maps in a place of its own there, as the stones of an arch. One alone fills it")]
internal sealed record LaidSheet {
    private readonly PixelExtent _extent;

    internal Seq<(LaidObject Object, Rectangle Place)> Rows { get; }

    [Description("Changes when a face of one of them takes another place in the maps")]
    internal UInt128 Number { get; }

    private LaidSheet(Seq<(LaidObject Object, Rectangle Place)> rows, PixelExtent extent) {
        (Rows, _extent) = (rows, extent);
        Number = rows is [var only] ? only.Object.Sheet : ContentKeys.Of("LaidSheet", hash => hash.Rows(rows, static (held, row)
            => held.Id(row.Object.Measured.Identity).Integer(row.Object.Sheet).Integer(row.Place.X).Integer(row.Place.Y)));
    }

    // --- [LAYING]

    [Description("Lays them in rows of falling height, in the order they are given where heights are equal. All were measured in texels of one width")]
    internal static Fin<LaidSheet> Of(Seq<LaidObject> objects) {
        Seq<(LaidObject Object, PixelExtent Extent)> sized = objects.Map(static laid => (Object: laid, laid.Measured.Surface.Coverage.Extent)).Strict();
        return sized is [var only] ? new LaidSheet([(only.Object, new Rectangle(0, 0, only.Extent.Width, only.Extent.Height))], only.Extent) : Stacked();

        Fin<LaidSheet> Stacked() {
            int width = int.Max(sized.Map(static row => row.Extent.Width).Max(1), (int)double.Ceiling(double.Sqrt(sized.Sum(static row => (double)row.Extent.Width * row.Extent.Height))));
            (Point next, int shelf, Seq<(int Index, LaidObject Object, Rectangle Place)> laid) = toSeq(sized.Map(static (row, index) => (Index: index, row.Object, row.Extent)).OrderByDescending(static row => row.Extent.Height))
                .Fold((Next: Point.Empty, Shelf: 0, Laid: Seq<(int Index, LaidObject Object, Rectangle Place)>()), (held, row) => {
                    bool fits = held.Next.X + row.Extent.Width <= width;
                    Point at = fits ? held.Next : new Point(0, held.Next.Y + held.Shelf);
                    return (new Point(at.X + row.Extent.Width, at.Y), int.Max(fits ? held.Shelf : 0, row.Extent.Height), held.Laid.Add((row.Index, row.Object, new Rectangle(at.X, at.Y, row.Extent.Width, row.Extent.Height))));
                });
            return PixelExtent.Validated(width, next.Y + shelf).Map(extent => new LaidSheet(toSeq(laid.OrderBy(static row => row.Index)).Map(static row => (row.Object, row.Place)).Strict(), extent));
        }
    }

    [Description("Takes a place in the maps of one object to the picture, both from the lower left")]
    internal Point2d At(Rectangle place, Point2d at)
        => new((place.X + (at.X * place.Width)) / _extent.Width, 1d - ((place.Y + ((1d - at.Y) * place.Height)) / _extent.Height));

    // --- [MAPS]

    internal Fin<PixelExtent> Extent(int side, Option<UnitsNet.Length> texel) => LaidObject.Sized(_extent, Rows[0].Object.Measured.Surface.Texel, side, texel);

    [Description("Width of one texel on the objects, for a picture of this size")]
    internal UnitsNet.Length Texel(PixelExtent extent) => Rows[0].Object.Measured.Surface.Texel * _extent.Width / extent.Width;

    [Description("The maps of all, known by the numbers they had before edits that moved none of their values")]
    internal IO<FinishMaps> Source
        => Rows is [var only] ? only.Object.Source : Rows.MapM(static row => row.Object.Source.Map(maps => (row.Place, Maps: maps))).Map(rows => new FinishMaps(
            ContentKeys.Of("LaidSheet", hash => hash.Integer(Number).Rows(rows, static (held, row) => held.Integer(row.Maps.Earlier.Last.IfNone(row.Maps.Identity)))),
            (extent, properties) => Read(rows, extent, properties)));

    private IO<MaterialMaps> Read(Seq<(Rectangle Place, FinishMaps Maps)> rows, PixelExtent extent, Seq<MaterialProperty> properties)
        => from finer in IO.lift(Fault.Unless(extent.Width >= _extent.Width && extent.Width % _extent.Width is 0, RhinoReason.Mismatched, (extent, _extent)).Map(_ => extent.Width / _extent.Width))
           from parts in rows.MapM(row => IO.lift(PixelExtent.Validated(finer * row.Place.Width, finer * row.Place.Height)).Bind(part => row.Maps.Read(part, properties))
               .Map(maps => (Window: new Rectangle(finer * row.Place.X, finer * row.Place.Y, finer * row.Place.Width, finer * row.Place.Height), Part: maps)))
           from laid in IO.lift(() => MaterialMaps.Laid(extent, parts[0].Part.Placement, parts))
           select laid;
}
