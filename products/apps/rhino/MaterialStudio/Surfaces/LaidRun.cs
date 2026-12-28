using System.Numerics;
using MaterialStudio.Editing;
using NetTopologySuite.Geometries;
using NetTopologySuite.Geometries.Prepared;
using NetTopologySuite.Operation.Union;
using Rasm.Editing;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.Materials;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FACES]

internal sealed record WallFace(SurfaceTarget Target, Plane Frame, ArcPolygon Outline, double Tolerance) {
    internal Seq<Placed<MasonryOpening>> Arches { get; init; }

    private readonly Seq<(Complex From, Complex To)> _sides = Outline.Flattened(Tolerance).Bind(static line => line.Zip(line.Tail, static (from, to) => (from, to))).Strict();

    internal Interval Across { get; } = new(Outline.Bounds.Min.X, Outline.Bounds.Max.X);
    internal Interval Up { get; } = new(Outline.Bounds.Min.Y, Outline.Bounds.Max.Y);

    private Seq<Interval> Solid(double level)
        => toSeq(_sides.Filter(side => (side.From.Imaginary > level) != (side.To.Imaginary > level))
            .Map(side => double.Lerp(side.From.Real, side.To.Real, (level - side.From.Imaginary) / (side.To.Imaginary - side.From.Imaginary))).Order().Chunk(2))
            .Filter(static pair => pair.Length is 2).Map(static pair => new Interval(pair[0], pair[1])).Strict();

    internal Seq<Interval> Piers => Upright(identity);

    internal Seq<Interval> Openings => Upright(static spans => spans.Zip(spans.Tail, static (left, right) => new Interval(left.T1, right.T0)).Strict());

    private Seq<Interval> Upright(Func<Seq<Interval>, Seq<Interval>> read) {
        Seq<double> levels = toSeq(_sides.Map(static side => side.From.Imaginary).Distinct().Order()).Strict();
        return levels.Zip(levels.Tail, (low, high) => read(Solid((low + high) / 2d))).Flatten().Filter(span => Stands(span.T0) && Stands(span.T1)).Distinct().Strict();

        bool Stands(double at) => _sides.Exists(side => double.Abs(side.From.Real - at) <= Tolerance && double.Abs(side.To.Real - at) <= Tolerance);
    }

    internal Seq<(Point3d From, Point3d To)> Lying(bool level, double at) {
        return _sides.Filter(side => On(side.From) && On(side.To)).Map(side => (Place(side.From), Place(side.To))).Strict();

        bool On(Complex corner) => double.Abs((level ? corner.Imaginary : corner.Real) - at) <= Tolerance;

        Point3d Place(Complex corner) => Frame.PointAt(corner.Real, corner.Imaginary);
    }

    internal Seq<(double At, bool Below)> Ledges {
        get {
            return Outline.Rings.Flatten().Bind(side => side.IsLine
                    ? Level(side.Start.Imaginary, side.End) ? Seq((side.Start + side.End) / 2d) : []
                    : Seq(side.Bounds.Min.Y, side.Bounds.Max.Y).Filter(at => !Level(at, side.Start) && !Level(at, side.End)).Map(at => new Complex(side.Center.Real, at)))
                .Map(at => (At: at.Imaginary, Below: Solid(at.Imaginary - 2d * Tolerance).Exists(span => span.IncludesParameter(at.Real)))).Distinct().Strict();

            bool Level(double at, Complex corner) => double.Abs(corner.Imaginary - at) <= Tolerance;
        }
    }

    internal Seq<Primitive> Courses(double from, double pitch)
        => toSeq(Range((int)double.Ceiling((Up.T0 - from) / pitch), (int)double.Floor(Up.Length / pitch) + 1)).Map(course => from + course * pitch)
            .Bind(level => Solid(level).Map<Primitive>(span => new Primitive.Path(Frame.PointAt(span.T0, level), Frame.PointAt(span.T1, level)))).Strict();

    internal WallFace Moved(double along, double up)
        => new(Target, Frame with { Origin = Frame.PointAt(-along, -up) }, Outline.Placed(new Complex(along, up), Complex.One), Tolerance) { Arches = Arches };

    internal bool Meets(WallFace next) {
        Vector3d apart = next.Frame.PointAt(next.Across.T0, 0d) - Frame.PointAt(Across.T1, 0d);
        return Frame.YAxis.IsParallelTo(next.Frame.YAxis) is 1 && (apart - apart * Frame.YAxis * Frame.YAxis).Length <= Tolerance;
    }

    internal bool Turns(WallFace next) => Frame.ZAxis.IsParallelTo(next.Frame.ZAxis) is not 1;

    // --- [READING]

    internal static Seq<SurfaceTarget> Targets(ReachedSurface surface)
        => (surface.Faces.IsEmpty ? Seq(ComponentIndex.Unset) : surface.Faces).Map(face => new SurfaceTarget(surface.Placed.Object.Id, face)).Strict();

    internal static IO<Seq<(GeometryBase Shape, Option<WallFace> Flat)>> Read(RhinoObject owner, SurfaceTarget target, double tolerance)
        => from shape in owner.Geometry.DuplicateFaces(target.Face.IsSet ? [target.Face] : [])
           from solid in shape is Extrusion extrusion ? Scopes.Acquired(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: true))).Map(static brep => (GeometryBase)brep) : IO.pure(shape)
           from openings in IO.lift(() => WallArches.Openings(owner))
           select solid is Brep brep ? toSeq(brep.Faces).Map(face => (Shape: (GeometryBase)face, Flat: Flat(face, target, tolerance).Map(flat => flat with {
               Arches = openings.Filter(opening => double.Abs(flat.Frame.DistanceTo(opening.Origin)) <= tolerance && opening.Z * flat.Frame.ZAxis < 0d).Strict(),
           }))).Strict() : [(solid, None)];

    private static Option<WallFace> Flat(BrepFace face, SurfaceTarget target, double tolerance) {
        Vector3d normal = face.NormalAt(face.Domain(0).Mid, face.Domain(1).Mid) * (face.OrientationIsReversed ? -1d : 1d);
        Vector3d up = double.Abs(normal.Z) > 1d - RhinoMath.SqrtEpsilon ? Vector3d.YAxis : Vector3d.ZAxis - normal.Z * normal;
        Plane frame = new(face.PointAt(face.Domain(0).Mid, face.Domain(1).Mid), Vector3d.CrossProduct(up, normal), up);
        return Conversions.Present(face.IsPlanar(tolerance), toSeq(face.Loops.Where(static loop => loop.LoopType is BrepLoopType.Outer or BrepLoopType.Inner)
                .OrderBy(static loop => loop.LoopType is BrepLoopType.Inner)).Choose(loop => Ring(loop, frame, tolerance)).Strict())
            .Filter(static rings => !rings.IsEmpty).Map(rings => new WallFace(target, frame, new ArcPolygon(rings[0], rings.Tail), tolerance)).Map(static flat => flat.Moved(-flat.Across.T0, 0d));
    }

    private static Option<Seq<ArcVertex>> Ring(BrepLoop loop, Plane frame, double tolerance) {
        const int Quarters = 4;
        using Curve? bound = loop.To3dCurve();
        return Optional(bound).Map(curve => ArcPolygon.Traced(at => On(curve.PointAt(at)), toSeq(Range(0, Quarters * curve.SpanCount))
            .Map(step => curve.SpanDomain(step / Quarters).ParameterAt((double)(step % Quarters) / Quarters)).Add(curve.Domain.T1).Strict(), tolerance).Init.Strict()).Filter(static ring => ring.Count > 1);

        Complex On(Point3d point) => new((point - frame.Origin) * frame.XAxis, (point - frame.Origin) * frame.YAxis);
    }
}

internal sealed record LaidFace(WallFace Face, ArcPolygon Outline, Transform Standing) {
    private const double Even = 1e-5;

    internal Guid Wall { get; init; } = Face.Target.Object;
    internal Option<MaterialOverrides> Own { get; init; }
    internal Seq<Placed<MasonryOpening>> Openings { get; init; }
    internal MaterialPieces Read { get; init; } = LaidSurface.Unread;

    internal Seq<MaterialPiece> Pieces => Read.Pieces;
    internal double PerMeter => (Standing * Vector3d.XAxis).Length;
    internal double Slack => Face.Tolerance / PerMeter;
    internal double Area => Outline.Area * PerMeter * PerMeter;
    internal Transform Onto { get; } = Standing.TryGetInverse(out Transform onto) ? onto : Transform.Unset;

    internal Option<Complex> Lands(Point3d point) {
        (Point3d at, Bounds box) = (Onto * point, Outline.Bounds);
        return Conversions.Present(new BoundingBox(box.Min.X, box.Min.Y, 0d, box.Max.X, box.Max.Y, 0d).ClosestPoint(at).DistanceTo(at) <= Slack, new Complex(at.X, at.Y));
    }

    internal IO<LaidFace> Laid(MaterialFinish finish, MaterialUnitState units = default)
        => MaterialPieces.Of(finish.Design, LaidSurface.Request(finish, Own, this) with { State = units }).Map(pieces => this with { Read = pieces });

    internal Seq<Polyline> Drawn(bool middles)
        => LaidSurface.Lines(Read, middles, Slack).Map(line => new Polyline(line.Map(at => Standing * new Point3d(at.Real, at.Imaginary, 0d)))).Strict();

    internal static Option<LaidFace> Of(WallFace face, Transform to, Transform placement) {
        (Complex origin, Complex across, Complex up) = (Flat((Vector3d)(to * face.Frame.Origin)), Flat(to * face.Frame.XAxis), Flat(to * face.Frame.YAxis));
        double turn = double.Sign(across.Cross(up));
        bool even = Complex.Abs(up - turn * Complex.ImaginaryOne * across) <= Even * Complex.Abs(across);
        Seq<Seq<ArcVertex>> rings = (even ? face.Outline.Shell.Cons(face.Outline.Holes) : face.Outline.Flattened(face.Tolerance).Map(static line => line.Init.Map(static at => new ArcVertex(at))))
            .Map(ring => ring.Map(vertex => vertex with { Position = origin + vertex.Position.Real * across + vertex.Position.Imaginary * up, Bulge = turn * vertex.Bulge }).Strict()).Strict();
        return to.TryGetInverse(out Transform back) ? Some(new LaidFace(face, new ArcPolygon(rings[0], rings.Tail), placement * back) {
            Openings = face.Arches.Map(opening => opening with { Origin = to * opening.Origin, X = to * opening.X, Y = to * opening.Y }).Strict(),
        }) : None;

        static Complex Flat(Vector3d at) => new(at.X, at.Y);
    }

    internal double Shared(LaidFace next) => Outline.Bounds.Max.X - next.Outline.Bounds.Min.X;

    internal bool RunsOn(LaidFace next, double longest, double joint) {
        return Shared(next) >= -joint && Shared(next) <= longest + joint && Own == next.Own
            && (Standing * Foot(Outline.Bounds.Max.X)).DistanceTo(next.Standing * Foot(next.Outline.Bounds.Min.X)) <= double.Max(Face.Tolerance, joint * PerMeter / 2d);

        Point3d Foot(double across) => new(across, Outline.Bounds.Min.Y, 0d);
    }
}

internal sealed record LaidMesh(Guid Wall, Seq<LaidMesh.Facet> Facets, Envelope Box) {
    private const double Smallest = 1e-12;
    private const double Beyond = 0.125;
    private const double Aside = 1e-7;
    private const int Halvings = 10;

    internal sealed record Facet(Geometry Region, Point3d Origin, Vector3d Across, Vector3d Up) {
        internal double Area => Region.Area * Vector3d.CrossProduct(Across, Up).Length;

        private Point3d At(double across, double up) => Origin + across * Across + up * Up;

        internal ((long, long, long), (long, long, long), (long, long, long)) Lying(Envelope wall, double tolerance) {
            return (Rounded(At(wall.MinX, wall.MinY)), Rounded(At(wall.MaxX, wall.MinY)), Rounded(At(wall.MinX, wall.MaxY)));

            (long, long, long) Rounded(Point3d at) => (Whole(at.X), Whole(at.Y), Whole(at.Z));

            long Whole(double length) => long.CreateSaturating(double.Round(length / tolerance, MidpointRounding.ToEven));
        }

        internal Seq<Polyline> Drawn(NetTopologySuite.Index.Strtree.STRtree<LineString> lines) {
            IPreparedGeometry face = PreparedGeometryFactory.Prepare(Region);
            return toSeq(lines.Query(Region.EnvelopeInternal)).Filter(face.Intersects).Map(line => face.Covers(line) ? line : line.Intersection(Region))
                .Bind(static kept => toSeq(Range(0, kept.NumGeometries)).Map(kept.GetGeometryN)).Filter(static part => part.Length > 0d)
                .Map(part => new Polyline(part.Coordinates.Select(point => At(point.X, point.Y)))).Strict();
        }

        internal static Option<Facet> Of((Point3d Place, Complex At) a, (Point3d Place, Complex At) b, (Point3d Place, Complex At) c) {
            (Vector3d first, Vector3d second) = (b.Place - a.Place, c.Place - a.Place);
            (Complex along, Complex beside) = (b.At - a.At, c.At - a.At);
            double turn = along.Cross(beside);
            return Conversions.Present(double.Abs(turn) > Smallest, turn).Map(held => {
                Vector3d across = (first * beside.Imaginary - second * along.Imaginary) / held;
                Vector3d up = (second * along.Real - first * beside.Real) / held;
                return new Facet(GeometryFactory.Default.CreatePolygon([Corner(a.At), Corner(b.At), Corner(c.At), Corner(a.At)]), a.Place - across * a.At.Real - up * a.At.Imaginary, across, up);
            });
        }
    }

    internal Option<MaterialOverrides> Own { get; init; }
    internal MaterialPieces Read { get; private init; } = LaidSurface.Unread;
    internal MaterialOrder Order { get; private init; } = LaidSurface.Unread.Order;
    internal double Slack { get; private init; }
    internal double Area => Facets.Sum(static facet => facet.Area);

    internal IO<LaidMesh> Laid(MaterialFinish finish, MaterialUnitState units)
        => MaterialPieces.Of(finish.Design, LaidSurface.Request(finish, Own, new LayoutWall { Outlines = [ArcPolygon.Rectangle(Box.MinX, Box.MinY, Box.MaxX, Box.MaxY)] }) with { State = units })
            .Map(pieces => this with { Read = pieces, Order = Counted(pieces) });

    internal Seq<Polyline> Drawn(bool middles) {
        NetTopologySuite.Index.Strtree.STRtree<LineString> lines = new();
        _ = LaidSurface.Lines(Read, middles, Slack).Iter(line => {
            LineString drawn = GeometryFactory.Default.CreateLineString([.. line.Map(Corner)]);
            lines.Insert(drawn.EnvelopeInternal, drawn);
        });
        return Facets.Bind(facet => facet.Drawn(lines)).Strict();
    }

    private MaterialOrder Counted(MaterialPieces read) {
        NetTopologySuite.Index.Strtree.STRtree<MaterialPiece> units = new();
        _ = toSeq(read.Pieces.DistinctBy(static piece => (piece.Element, piece.Place))).Iter(piece => units.Insert(new Envelope(Middle(piece)), piece));
        FrozenSet<LayoutEntry> special = read.Order.Bought.Choose(static bought => bought.Kind).ToFrozenSet();
        return new([], toSeq(Facets.Bind(facet => {
            IPreparedGeometry face = PreparedGeometryFactory.Prepare(facet.Region);
            return toSeq(units.Query(facet.Region.EnvelopeInternal)).Filter(unit => face.Contains(GeometryFactory.Default.CreatePoint(Middle(unit))));
        }).GroupBy(unit => (unit.Lot, Kind: unit.Kind.Filter(special.Contains), Size: unit.Stock.IfNone(unit.Size)))).Map(static alike => new BoughtUnits(alike.Key.Lot, alike.Key.Kind,
            (UnitsNet.Length.FromMeters(alike.Key.Size.Length), UnitsNet.Length.FromMeters(alike.Key.Size.Height), UnitsNet.Length.FromMeters(alike.Key.Size.Depth)), alike.Count())).Strict(), 0);

        static Coordinate Middle(MaterialPiece piece) => Corner(piece.Middle + new Complex(Aside, 2d * Aside));
    }

    private static Coordinate Corner(Complex at) => new(at.Real, at.Imaginary);

    // --- [READING]

    internal static IO<Option<LaidMesh>> Of(RhinoDoc doc, MaterialFinish finish, PlacedObject placed, GeometryBase shape, UnitsNet.Length detail) {
        double formed = finish.Formed.Meters.ToDouble();
        return from meshing in use(() => new MeshingParameters { Tolerance = Quantities.As(detail, doc.ModelUnits) })
               from meshes in MeshRequest.Tessellate(shape, MeshType.Render, Some(meshing))
               from corners in Followed(triangles => finish.Repeats(doc, placed, triangles), meshes.Bind(static mesh => {
                   Point3d[] places = mesh.Vertices.ToPoint3dArray();
                   return toSeq(mesh.Faces.ToIntArray(asTriangles: true)).Map(corner => places[corner]);
               }).Strict(), (detail / finish.Width).ToDouble(), Halvings)
               select Unrolled(toSeq(corners.Map(corner => (Place: placed.Placement * corner.Place, At: new Complex(corner.Share.X, corner.Share.Y - 1d) * formed)).Chunk(3))
                   .Choose(static at => Facet.Of(at[0], at[1], at[2])).Strict());

        Option<LaidMesh> Unrolled(Seq<Facet> facets) {
            Envelope box = facets.Fold(new Envelope(), static (held, facet) => held.ExpandedBy(facet.Region.EnvelopeInternal));
            double beyond = Beyond * formed;
            return Conversions.Present(!facets.IsEmpty, new LaidMesh(placed.Owner.Id, toSeq(facets.GroupBy(facet => facet.Lying(box, doc.ModelAbsoluteTolerance))).Map(static same => toSeq(same).Strict())
                .Map(static same => same[0] with { Region = UnaryUnionOp.Union(same.Map(static facet => facet.Region)) }).Strict(),
                new Envelope(box.MinX - beyond, box.MaxX + beyond, box.MinY - beyond, box.MaxY + beyond)) { Slack = (detail / finish.Width).ToDouble() * formed });
        }
    }

    private static IO<Seq<(Point3d Place, Point3d Share)>> Followed(Func<Seq<Point3d>, IO<Seq<Point3d>>> read, Seq<Point3d> triangles, double slack, int halvings) {
        return from shares in read(triangles)
               from between in read(toSeq(triangles.Chunk(3)).Bind(static at => Seq(Middle(at[0], at[1]), Middle(at[1], at[2]), Middle(at[2], at[0]))).Strict())
               let parts = toSeq(triangles.Zip(shares, static (place, share) => (Place: place, Share: share)).Chunk(3)).Zip(toSeq(between.Chunk(3)))
                   .Partition(row => toSeq(Range(0, 3)).ForAll(side => Middle(row.First[side].Share, row.First[(side + 1) % 3].Share) - row.Second[side] is var off && double.Hypot(off.X, off.Y) <= slack))
               from finer in halvings is 0 || parts.Second.IsEmpty ? IO.pure(Seq<(Point3d Place, Point3d Share)>())
                   : Followed(read, parts.Second.Bind(static row => Quartered(row.First[0].Place, row.First[1].Place, row.First[2].Place)).Strict(), slack, halvings - 1)
               select (parts.First.Bind(static row => toSeq(row.First)) + finer).Strict();

        static Point3d Middle(Point3d from, Point3d to) => (from + to) / 2d;

        static Seq<Point3d> Quartered(Point3d a, Point3d b, Point3d c) {
            (Point3d ab, Point3d bc, Point3d ca) = (Middle(a, b), Middle(b, c), Middle(c, a));
            return [a, ab, ca, ab, b, bc, ca, bc, c, ab, bc, ca];
        }
    }
}

internal sealed record LaidSurface(Seq<LaidFace> Faces, Seq<LaidMesh> Meshes, int Left) {
    internal static LaidSurface Empty { get; } = new([], [], 0);
    internal static MaterialPieces Unread { get; } = new([], new MaterialOrder([], [], 0));

    public static LaidSurface operator +(LaidSurface held, LaidSurface next) => new(held.Faces + next.Faces, held.Meshes + next.Meshes, held.Left + next.Left);

    internal static IO<LaidSurface> Worn(RhinoDoc doc, DocumentUnits units, MaterialFinish finish, ReachedSurface surface, Option<UnitsNet.Length> detail = default) {
        PlacedObject placed = surface.Placed;
        return (from read in WallFace.Targets(surface).MapM(target => WallFace.Read(placed.Object, target, units.Tolerances.Absolute))
                let parts = read.Flatten().Strict()
                let flats = parts.Choose(static part => part.Flat).Strict()
                from lies in finish.Lying(doc, placed, flats.Map(static face => new Rectangle3d(face.Frame, face.Across, face.Up)).Strict())
                from worn in Calls.Maybe(() => placed.Object.GetRenderMaterial(surface.Faces.Head.IfNone(ComponentIndex.Unset)))
                from own in worn.Filter(material => ObjectForming.IsFormed(material) && MaterialFinish.Of(material).ToOption().Bind(identity).Exists(held => held.Design == finish.Design))
                    .Traverse(_ => MaterialOverrides.Read([placed]).Map(static held => held.Head.Map(static row => row.Overrides))).As()
                let faces = flats.Zip(lies).Choose(row => row.Second.Bind(to => LaidFace.Of(row.First, to, placed.Placement)).Map(face => face with { Wall = placed.Owner.Id, Own = own.Bind(identity) })).Strict()
                let bent = parts.Filter(part => !faces.Exists(face => part.Flat.Exists(flat => ReferenceEquals(face.Face, flat)))).Strict()
                from meshes in detail.Traverse(finest => bent.MapM(part => LaidMesh.Of(doc, finish, placed, part.Shape, finest))).As()
                let followed = meshes.IfNone([]).Somes().Map(mesh => mesh with { Own = own.Bind(identity) }).Strict()
                select new LaidSurface(faces, followed, bent.Count - followed.Count)).Bracket().OnMainThread;
    }

    internal static string Told(int left, string reason)
        => left is 0 ? "" : LocalText.Write(" {count, plural, one {One face is} other {{count, number} faces are}} left out, as {reason}.", ("count", left), ("reason", reason));

    internal static LayoutRequest Request(MaterialFinish finish, Option<MaterialOverrides> own, params Seq<LaidFace> faces)
        => Request(finish, own, own.IsSome ? WallArches.Wall(finish, faces) : new LayoutWall { Outlines = faces.Map(static face => face.Outline).Strict() });

    internal static LayoutRequest Request(MaterialFinish finish, Option<MaterialOverrides> own, LayoutWall wall)
        => own.Match(
            Some: held => new LayoutRequest { Instance = held.On(wall) },
            None: () => new LayoutRequest { Instance = MaterialInstance.Of(wall), Tile = Some((finish.Formed, finish.Formed)) });

    internal static bool IsRounded(MaterialPieces read) => read.Pieces.Exists(static piece => piece.Outline.Shell.Exists(static side => !side.IsCut && side.Bulge is not 0d));

    internal static Seq<Seq<Complex>> Lines(MaterialPieces read, bool middles, double slack)
        => (middles ? read.Middles() : read.Edges()).Map(path => ArcPolygon.Flattened(path, slack)).Strict();
}

// --- [WALLS]

internal sealed record CutPiece(LaidFace Face, MaterialPiece Piece) {
    private Bounds Box { get; } = Piece.Outline.Bounds;

    internal double Length => Box.Size.X * Face.PerMeter;
    internal double Height => Box.Size.Y * Face.PerMeter;

    internal bool Ends(bool level, double line, double slack)
        => level ? (double.Abs(Box.Min.Y - line) <= slack || double.Abs(Box.Max.Y - line) <= slack) && Box.Size.Y < Piece.Extent.Imaginary - slack
            : (double.Abs(Box.Min.X - line) <= slack || double.Abs(Box.Max.X - line) <= slack) && Box.Size.X < Piece.Extent.Real - slack;
}

internal sealed record LaidRun(Seq<Seq<LaidFace>> Runs, Seq<LaidMesh> Meshes, Seq<MaterialOrder> Orders, (double Cut, double Header) Least, double Joint) {
    private const double Sliver = 0.02;

    internal int Left { get; private init; }

    internal Seq<LaidFace> Faces => Runs.Flatten().Strict();

    private Seq<MaterialPieces> Pieces => Faces.Map(static face => face.Read) + Meshes.Map(static mesh => mesh.Read);

    internal double Widest => Pieces.Bind(static read => read.Joints).Map(static joint => joint.Width).Max(0d);

    internal bool LacksShapes => Pieces.Exists(static read => read.Pieces.Exists(static piece => !piece.IsTraced));

    internal Seq<(Guid Wall, Seq<Polyline> Lines, bool Meshed)> Drawn(bool middles)
        => (Faces.Map(face => (face.Wall, face.Drawn(middles), false)) + Meshes.Map(mesh => (mesh.Wall, mesh.Drawn(middles), true))).Strict();

    internal Seq<CutPiece> Cuts { get; } = Runs.Bind(run => run.Map((face, at) => face.Pieces
        .Filter(piece => piece.IsCut && Shown(piece) is > Sliver and < 1d - Sliver && !Turns(run, at, piece.Outline.Bounds, Least.Header, Joint) && !Passes(run, at, piece, Joint))
        .Map(piece => new CutPiece(face, piece)))).Flatten().Strict();

    private static bool Turns(Seq<LaidFace> run, int at, Bounds box, double header, double joint) {
        Bounds face = run[at].Outline.Bounds;
        return (at > 0 && box.Min.X - face.Min.X <= joint / 2d && Bends(run[at - 1].Shared(run[at])))
            || (at < run.Count - 1 && face.Max.X - box.Max.X <= joint / 2d && run[at].Shared(run[at + 1]) >= header - joint && box.Size.X >= header);

        bool Bends(double shared) => shared >= header - joint ? box.Size.X >= header : shared > joint / 2d && double.Abs(box.Size.X - shared) <= joint / 2d;
    }

    private static bool Passes(Seq<LaidFace> run, int at, MaterialPiece piece, double joint) {
        (Bounds face, Bounds box) = (run[at].Outline.Bounds, piece.Outline.Bounds);
        return box.Size.Y >= piece.Extent.Imaginary - joint / 4d
            && ((at > 0 && box.Min.X - face.Min.X <= joint / 2d && Goes(run[at - 1])) || (at < run.Count - 1 && face.Max.X - box.Max.X <= joint / 2d && Goes(run[at + 1])));

        bool Goes(LaidFace next)
            => !run[at].Face.Turns(next.Face) && next.Pieces.Exists(part => part.Element == piece.Element && part.Place == piece.Place && part.Outline.Bounds.Size.X + box.Size.X >= piece.Extent.Real - joint / 4d);
    }

    internal int Mitered => Runs.Sum(run => run.Zip(run.Tail).Filter(pair => pair.First.Face.Turns(pair.Second.Face) && pair.First.Shared(pair.Second) <= Joint / 2d).Sum(pair
        => pair.First.Pieces.Count(piece => pair.First.Outline.Bounds.Max.X - piece.Outline.Bounds.Max.X <= Joint / 4d)
            + pair.Second.Pieces.Count(piece => piece.Outline.Bounds.Min.X - pair.Second.Outline.Bounds.Min.X <= Joint / 4d)));

    internal int Whole => Runs.Sum(run => run.Bind(static face => face.Pieces).Filter(static piece => Shown(piece) > Sliver).Map(static piece => (piece.Element, piece.Place)).Distinct()
        .Except(Cuts.Filter(cut => run.Exists(face => ReferenceEquals(face, cut.Face))).Map(static cut => (cut.Piece.Element, cut.Piece.Place))).Count());

    internal bool IsShort(CutPiece cut) => cut.Length < Least.Cut * cut.Face.PerMeter;

    internal Option<CutPiece> Cut(Seq<WallFace> faces, bool level, double line)
        => toSeq(Faces.Filter(laid => faces.Exists(face => ReferenceEquals(face, laid.Face))).Bind(laid => {
            double on = level ? laid.Outline.Bounds.Min.Y + (line - laid.Face.Up.T0) / laid.PerMeter : laid.Outline.Bounds.Min.X + (line - laid.Face.Across.T0) / laid.PerMeter;
            return Cuts.Filter(cut => ReferenceEquals(cut.Face, laid) && cut.Ends(level, on, Joint / 4d));
        }).OrderBy(cut => level ? cut.Height : cut.Length)).Head;

    internal (Option<CutPiece> Left, Option<CutPiece> Right) Beside((Seq<WallFace> Faces, Seq<double> Ends) wall, double at, double tolerance)
        => (toSeq(wall.Ends.Filter(end => end <= at + tolerance).OrderDescending()).Head.Bind(end => Cut(wall.Faces, level: false, end)),
            toSeq(wall.Ends.Filter(end => end >= at - tolerance).Order()).Head.Bind(end => Cut(wall.Faces, level: false, end)));

    internal Option<BrickCorner> Corner(FaceHit hit)
        => from laid in Faces.Find(face => face.Wall == hit.Object.Id && face.Lands(hit.At).IsSome)
           from at in laid.Lands(hit.At)
           from piece in laid.Read.At(at)
           let half = piece.Extent / 2d
           let box = laid.Outline.Bounds
           from corner in toSeq(Seq((Right: false, Top: false), (Right: true, Top: false), (Right: false, Top: true), (Right: true, Top: true))
               .Map(row => (row.Right, row.Top, At: piece.Middle + new Complex(row.Right ? half.Real : -half.Real, row.Top ? half.Imaginary : -half.Imaginary)))
               .Filter(row => row.At.Real >= box.Min.X - laid.Slack && row.At.Real <= box.Max.X + laid.Slack && row.At.Imaginary >= box.Min.Y - laid.Slack && row.At.Imaginary <= box.Max.Y + laid.Slack)
               .OrderBy(row => Complex.Abs(row.At - at))).Head
           from place in laid.Face.Frame.RemapToPlaneSpace(laid.Standing * new Point3d(corner.At.Real, corner.At.Imaginary, 0d), out Point3d spot) ? Some(spot) : None
           select new BrickCorner(laid.Face, place.X, place.Y, corner.Right, corner.Top, piece.Extent.Real * laid.PerMeter);

    internal double Narrowest => Cuts.Map(static cut => cut.Length).Min(double.PositiveInfinity);

    internal int Bought => Orders.Bind(static order => order.Bought).Sum(static bought => bought.Count);

    internal static Seq<(string Name, int Count)> Specials(Seq<MaterialOrder> orders)
        => toSeq(orders.Bind(static order => order.Bought).Choose(static bought => bought.Kind.Map(kind => (Name: kind.Name.Map(static name => name.Replace('_', ' ')).IfNone("special"), bought.Count)))
            .GroupBy(static bought => bought.Name).Select(static alike => (alike.Key, alike.Sum(static bought => bought.Count)))).Strict();

    internal static double Width(Seq<LayoutJoint> joints, bool beside)
        => joints.Filter(joint => (joint.First.Place.Course == joint.Second.Place.Course) == beside).Map(static joint => joint.Width).DefaultIfEmpty().Average();

    private static double Shown(MaterialPiece piece) => piece.Outline.Area / (piece.Size.Length * piece.Size.Height);

    internal static IO<LaidRun> Read(MaterialFinish finish, LaidSurface surface, MaterialUnitState units = default)
        => (from read in surface.Faces.MapM(face => face.Laid(finish, units))
            from meshes in surface.Meshes.MapM(mesh => mesh.Laid(finish, units))
            let longest = read.Bind(static face => face.Pieces).Map(static piece => piece.Size.Length).Max(0d)
            let joint = Width(read.Bind(static face => face.Read.Joints).Strict(), beside: true)
            let least = UnitLayout.Of(finish.Design).Last.Bind(layout => layout.Least.Member.Read(finish.Design)).IfNone(0d)
            let runs = Chains(read, (face, next) => face.RunsOn(next, longest, joint))
            from orders in runs.MapM(run => run is [var only] ? IO.pure(only.Read.Order) : MaterialOrder.Of(finish.Design, LaidSurface.Request(finish, run[0].Own, run) with { State = units }))
            select new LaidRun(runs, meshes, (orders + meshes.Map(static mesh => mesh.Order)).Strict(),
                (least * (longest + joint) - 5d * joint / 4d, longest / 2d - 3d * joint / 4d), joint) { Left = surface.Left }).OffMainThread;

    internal static Seq<Seq<T>> Chains<T>(Seq<T> all, Func<T, T, bool> meets) where T : class {
        return all.Head.Map(first => {
            Seq<T> after = Followed(first, all.Tail, meets);
            Seq<T> before = Followed(first, Rest(after), (at, next) => meets(next, at));
            return (before.Rev() + first.Cons(after)).Strict().Cons(Chains(Rest(before + after), meets)).Strict();
        }).IfNone([]);

        Seq<T> Rest(Seq<T> taken) => all.Tail.Filter(held => !taken.Exists(row => ReferenceEquals(row, held))).Strict();

        static Seq<T> Followed(T first, Seq<T> others, Func<T, T, bool> meets)
            => toSeq(LanguageExt.List.unfold((At: first, Others: others), held => held.Others.Find(next => meets(held.At, next))
                .Map(next => (next, (At: next, Others: held.Others.Filter(other => !ReferenceEquals(other, next)).Strict()))))).Strict();
    }
}
